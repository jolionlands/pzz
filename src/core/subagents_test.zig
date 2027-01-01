//! Row P20 (`P20-SUBAGENTS`): the `subagent` and `bg_wait` tools of the
//! owner's `pi-subagents` package, native.
//!
//! The tools carry the package's own names, schemas, descriptions and result
//! texts (`.pi-ref/packages/pi-subagents@0.73.1`); the run model behind them
//! is pz's. The tests drive the run model with pz's child-agent test
//! harness, so no provider and no network are involved.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const subagents = @import("subagents.zig");
const agent_defs = @import("subagent_agents.zig");
const plugin = @import("tools/plugin.zig");
const rpc = @import("agent.zig");
const tools = @import("tools.zig");

/// The policy hash the parent and the child agree on. The harness answers
/// the handshake with the hash it is given.
const policy_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// The fields pz's `subagent` schema declares: the ones the tool acts on, and
/// `action` for `{action:"list"}`. Two more are accepted and not told to the
/// model: `capabilities` does nothing, `maxRuntimeMs` is another name.
const package_subagent_fields = [_][]const u8{
    "agent",      "task",        "action",                     "model",    "async", "timeoutMs",
    "toolBudget", "usageBudget", "checkpointBeforeDeadlineMs", "worktree",
};

/// The fields of pz's `bg_wait` schema (`supported_bg_wait_fields`).
const package_bg_wait_fields = [_][]const u8{ "id", "all", "timeoutMs" };

/// A spawner that starts pz's child-agent test harness, so the run model
/// can be exercised without a provider.
const Harness = struct {
    /// The harness's absolute path, for a child that starts in another
    /// directory. Null takes the build's own path.
    exe: ?[]const u8 = null,
    mode: rpc.ChildMode = .echo,
    /// The pid of the last child, so a test can prove it is dead.
    pid: std.atomic.Value(i64) = .init(0),

    fn spawned(self: *const Harness) bool {
        return self.pid.load(.acquire) != 0;
    }

    fn spawn(context: ?*const anyopaque, alloc: std.mem.Allocator, agent_id: []const u8, hash: []const u8, cwd: ?[]const u8) !rpc.ChildProc {
        const raw: *const anyopaque = context.?;
        const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
        const build_options = @import("build_options");
        const exe = self.exe orelse build_options.agent_child_harness_path;
        const child = try rpc.ChildProc.spawnHarnessIn(alloc, exe, self.mode, agent_id, hash, cwd);
        if (builtin.os.tag == .windows) {
            // The child tree is owned by a job object there; the run's own
            // cleanup is what the test checks.
            self.pid.store(-1, .release);
        } else {
            self.pid.store(if (child.proc.id) |id| @intCast(id) else 0, .release);
        }
        return child;
    }

    fn spawner(self: *@This()) subagents.Spawner {
        return .{ .context = self, .spawn_fn = spawn };
    }
};

/// A cancel source the test can trip.
const CancelFlag = struct {
    canceled: std.atomic.Value(bool) = .init(false),
    after_spawn: ?*const Harness = null,
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },

    const Bind = tools.CancelSrc.Bind(CancelFlag, isCanceled);

    fn isCanceled(self: *CancelFlag) bool {
        if (self.after_spawn) |harness| return harness.spawned();
        return self.canceled.load(.acquire);
    }
};

/// Whether the process is still there. A child the run killed and reaped is
/// gone.
fn processAlive(pid: i64) bool {
    if (builtin.os.tag == .windows) {
        return false;
    } else {
        const p: std.posix.pid_t = @intCast(pid);
        std.posix.kill(p, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return false,
            else => return true,
        };
        return true;
    }
}

/// Waits until the job's output holds the text, or the time is up.
fn waitForOutput(job: *subagents.Job, alloc: std.mem.Allocator, needle: []const u8, timeout_ms: i64) !bool {
    const deadline = iog.unixMilli() + timeout_ms;
    while (true) {
        const text = try job.outputCopy(alloc);
        defer alloc.free(text);
        if (std.mem.indexOf(u8, text, needle) != null) return true;
        if (iog.unixMilli() >= deadline) return false;
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
}

/// The pid of the child the worker thread started. The worker starts the
/// child after the call that queued the job returned, so a test waits for
/// it.
fn waitForPid(harness: *Harness, timeout_ms: i64) ?i64 {
    const deadline = iog.unixMilli() + timeout_ms;
    while (true) {
        const pid = harness.pid.load(.acquire);
        if (pid != 0) return pid;
        if (iog.unixMilli() >= deadline) return null;
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
}

test "P20 the two tools carry the package's names, schemas and descriptions" {
    const alloc = std.testing.allocator;
    // The inventory (the Pi profile inventory, row P20) records the two
    // tool names of the `pi-subagents` package; the package itself
    // (`.pi-ref/packages/pi-subagents@0.73.1`) registers them under these
    // names.
    try std.testing.expectEqualStrings("subagent", subagents.subagent_name);
    try std.testing.expectEqualStrings("bg_wait", subagents.bg_wait_name);

    const subagent_at = plugin.indexOf("subagent") orelse return error.TestUnexpectedResult;
    const bg_wait_at = plugin.indexOf("bg_wait") orelse return error.TestUnexpectedResult;
    const subagent_spec = plugin.table[subagent_at];
    const bg_wait_spec = plugin.table[bg_wait_at];

    // The published definition is the one the module declares.
    try std.testing.expectEqualStrings(subagents.subagent_description, subagent_spec.description);
    try std.testing.expectEqualStrings(subagents.subagent_schema_json, subagent_spec.schema_json);
    try std.testing.expectEqualStrings(subagents.bg_wait_description, bg_wait_spec.description);
    try std.testing.expectEqualStrings(subagents.bg_wait_schema_json, bg_wait_spec.schema_json);

    // The tools belong to the `pi-subagents` package and to no other one.
    try std.testing.expect(plugin.matchesPackageTool(subagent_spec, "pi-subagents"));
    try std.testing.expect(plugin.matchesPackageTool(bg_wait_spec, "pi-subagents"));
    try std.testing.expect(!plugin.matchesPackageTool(subagent_spec, "pi-web-access"));
    try std.testing.expect(!plugin.matchesPackageTool(subagent_spec, "pi-subagents-2"));

    // The `subagent` schema is the package's: every field it declares, and
    // no other.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, subagents.subagent_schema_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expectEqualStrings("object", parsed.value.object.get("type").?.string);
    const properties = parsed.value.object.get("properties").?.object;
    try std.testing.expectEqual(@as(usize, package_subagent_fields.len), properties.count());
    for (package_subagent_fields) |field| {
        try std.testing.expect(properties.contains(field));
    }
    // Every field of the package's schema is optional.
    try std.testing.expect(parsed.value.object.get("required") == null);

    // The `bg_wait` schema is the package's too.
    var waited = try std.json.parseFromSlice(std.json.Value, alloc, subagents.bg_wait_schema_json, .{});
    defer waited.deinit();
    try std.testing.expect(waited.value == .object);
    const wait_properties = waited.value.object.get("properties").?.object;
    try std.testing.expectEqual(@as(usize, package_bg_wait_fields.len), wait_properties.count());
    for (package_bg_wait_fields) |field| {
        try std.testing.expect(wait_properties.contains(field));
    }
    try std.testing.expect(waited.value.object.get("required") == null);

    // The descriptions say what the tools do, and name nothing they do not.
    try std.testing.expect(std.mem.indexOf(u8, subagents.subagent_description, "Run one agent on one task") != null);
    try std.testing.expect(std.mem.indexOf(u8, subagents.subagent_description, "{\"action\":\"list\"}") != null);
    for ([_][]const u8{ "workflow", "chain", "lane", "mission", "schedule" }) |word|
        try std.testing.expect(std.mem.indexOf(u8, subagents.subagent_description, word) == null);
    try std.testing.expect(std.mem.indexOf(u8, subagents.bg_wait_description, "Wait for background jobs") != null);
    try std.testing.expect(std.mem.indexOf(u8, subagents.bg_wait_description, "{ all: true }") != null);

    try std.testing.expectEqualStrings("Start agents only when the user or the project instructions ask for them.", subagents.subagent_prompt_guidelines[0]);
}

test "P20 the arguments of the two tools are the package's fields" {
    const alloc = std.testing.allocator;

    const good = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"do it\",\"model\":\"m\",\"async\":true,\"timeoutMs\":1000}", .{});
    defer good.deinit();
    const parsed_args = try subagents.parseSubagentArgs(good.value);
    try std.testing.expectEqualStrings("scout", parsed_args.agent);
    try std.testing.expectEqualStrings("do it", parsed_args.task);
    try std.testing.expectEqualStrings("m", parsed_args.model.?);
    try std.testing.expect(parsed_args.background);
    try std.testing.expectEqual(@as(i64, 1000), parsed_args.timeout_ms);
    try std.testing.expectEqualStrings("scout", parsed_args.agentId());

    // A shape the schema does not allow is refused.
    const bad = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\"}", .{});
    defer bad.deinit();
    try std.testing.expectError(error.InvalidArgs, subagents.parseSubagentArgs(bad.value));
    const bad_wait = try std.json.parseFromSlice(std.json.Value, alloc, "{\"timeoutMs\":0}", .{});
    defer bad_wait.deinit();
    try std.testing.expectError(error.InvalidArgs, subagents.parseBgWaitArgs(bad_wait.value));
    const conflict = try std.json.parseFromSlice(std.json.Value, alloc, "{\"id\":\"subagent-1\",\"all\":true}", .{});
    defer conflict.deinit();
    try std.testing.expectError(error.InvalidArgs, subagents.parseBgWaitArgs(conflict.value));

    // The fields pz does not act on are named in the error the tool answers
    // with.
    const workflow = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"do it\",\"workflowScript\":\"return 1\"}", .{});
    defer workflow.deinit();
    try std.testing.expectEqualStrings("workflowScript", subagents.unsupportedSubagentField(workflow.value).?);
    const action = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"do it\",\"action\":\"list\"}", .{});
    defer action.deinit();
    try std.testing.expectEqualStrings("action", subagents.unsupportedSubagentField(action.value).?);
    const non_blocking = try std.json.parseFromSlice(std.json.Value, alloc, "{\"id\":\"subagent-1\",\"nonBlocking\":true}", .{});
    defer non_blocking.deinit();
    try std.testing.expectEqualStrings("nonBlocking", subagents.unsupportedBgWaitField(non_blocking.value).?);
}

test "P20 the package's schemas pass pz's own argument check" {
    const alloc = std.testing.allocator;

    // The model's arguments are checked against the published schema before
    // the handler sees them: the package's schema has to be one pz can
    // check, keyword for keyword.
    const args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"do it\",\"model\":\"m\"}", .{});
    defer args.deinit();
    const checked = try plugin.check(alloc, "subagent", subagents.subagent_schema_json, true, "{\"agent\":\"scout\",\"task\":\"do it\",\"model\":\"m\"}");
    defer checked.deinit(alloc);
    switch (checked) {
        .valid => |json| {
            try std.testing.expect(std.mem.indexOf(u8, json, "scout") != null);
        },
        .invalid => |message| {
            std.debug.print("the package's schema refused the arguments: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }

    // The wait tool's schema too.
    const waited = try plugin.check(alloc, "bg_wait", subagents.bg_wait_schema_json, true, "{\"id\":\"subagent-1\",\"timeoutMs\":1000}");
    defer waited.deinit(alloc);
    switch (waited) {
        .valid => {},
        .invalid => |message| {
            std.debug.print("the package's wait schema refused the arguments: {s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    }
}

test "P20 a foreground subagent run returns the child's answer" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    const outcome = try run.runForeground(.{ .agent = "scout", .task = "count the files" }, null);
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    try std.testing.expectEqualStrings("echo:count the files", outcome.text);
    try std.testing.expectEqual(subagents.JobState.done, outcome.state);

    // The job is in the run's list, with the id the tool hands out.
    try std.testing.expectEqual(@as(usize, 1), run.jobList().len);
    try std.testing.expectEqualStrings("subagent-1", run.jobList()[0].id);
    try std.testing.expectEqualStrings("scout", run.jobList()[0].agent_id);
}

test "P20 a background subagent run and bg_wait collect the answer" {
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});

    var ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = &run };
    var start = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"do it\",\"async\":true}", .{});
    defer start.deinit();
    var started = try subagents.executeSubagent(&ctx, start.value);
    defer started.deinit(alloc);
    try std.testing.expect(!started.is_err);
    // The package's own text of a run that started in the background.
    try std.testing.expect(std.mem.indexOf(u8, started.text, "Async: scout [subagent-1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, started.text, "The async run is detached.") != null);
    try std.testing.expect(std.mem.indexOf(u8, started.text, "bg_wait({ id: \"subagent-1\" })") != null);
    try std.testing.expect(std.mem.indexOf(u8, started.text, "action: \"status\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, started.text, "auto-drains") == null);

    // `bg_wait` collects the answer of the job.
    var wait_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"id\":\"subagent-1\",\"timeoutMs\":5000}", .{});
    defer wait_args.deinit();
    var waited = try subagents.executeBgWait(&ctx, wait_args.value);
    defer waited.deinit(alloc);
    try std.testing.expect(!waited.is_err);
    // The package's shape: the wait, the run, and its outcome.
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "Waited ") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "for run \"subagent-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "Outcome: 1 complete.") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "echo:do it") != null);

    // A job id this run does not know is an error, not an empty answer.
    var unknown = try std.json.parseFromSlice(std.json.Value, alloc, "{\"id\":\"subagent-99\"}", .{});
    defer unknown.deinit();
    var missing = try subagents.executeBgWait(&ctx, unknown.value);
    defer missing.deinit(alloc);
    try std.testing.expect(missing.is_err);
}

test "PZZ fleet pre-canceled foreground jobs never spawn a child" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{};
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    var flag: CancelFlag = .{ .canceled = .init(true) };
    const outcome = try run.runForeground(.{ .agent = "scout", .task = "skip" }, &flag.cancel_src);
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    try std.testing.expectEqual(subagents.JobState.canceled, outcome.state);
    try std.testing.expect(!harness.spawned());
}

test "P20 a cancelled subagent run stops the child and kills it" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    var flag: CancelFlag = .{ .after_spawn = &harness };
    const outcome = try run.runForeground(.{ .agent = "scout", .task = "a long task" }, &flag.cancel_src);
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    try std.testing.expectEqual(subagents.JobState.canceled, outcome.state);

    // The child is dead: the run killed it before it returned. On Windows the
    // job object that owns the child tree is closed with the child.
    if (builtin.os.tag != .windows) {
        const pid = harness.pid.load(.acquire);
        try std.testing.expect(pid > 0);
        try std.testing.expect(!processAlive(pid));
    }
}

test "P20 bg_wait reports a running job and a stop ends it" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    const job_id = try run.spawnBackground(.{ .agent = "scout", .task = "a long task" });
    try std.testing.expectEqualStrings("subagent-1", job_id);

    // The child answers nothing, so the job is still running when the wait is
    // over.
    const pid = waitForPid(&harness, 5000) orelse return error.TestUnexpectedResult;
    const waited = try run.wait(job_id, 100);
    try std.testing.expect(waited.timed_out);
    try std.testing.expectEqual(subagents.JobState.running, waited.state);

    // A stop ends the job and kills the child.
    try run.stop(job_id);
    const stopped = try run.wait(job_id, 5000);
    try std.testing.expect(!stopped.timed_out);
    try std.testing.expectEqual(subagents.JobState.canceled, stopped.state);
    if (builtin.os.tag != .windows) {
        try std.testing.expect(!processAlive(pid));
    }
}

test "P20 a steer reaches the running child" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    const job_id = try run.spawnBackground(.{ .agent = "scout", .task = "a long task" });
    const job = run.findJob(job_id) orelse return error.TestUnexpectedResult;
    try run.steer(job_id, "look here");

    // The child answers the steer with the text it received.
    try std.testing.expect(try waitForOutput(job, alloc, "steer:look here", 5000));

    // A steer for a job that is not running is refused.
    try run.stop(job_id);
    _ = try run.wait(job_id, 5000);
    try std.testing.expectError(error.NotRunning, run.steer(job_id, "too late"));
}

test "P20 the run ends every child it started" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);

    const job_id = try run.spawnBackground(.{ .agent = "scout", .task = "a long task" });
    try std.testing.expectEqualStrings("subagent-1", job_id);
    const pid = waitForPid(&harness, 5000);

    // The run ends: the child is stopped and killed with it.
    run.deinit();
    if (builtin.os.tag != .windows) {
        const child_pid = pid orelse return error.TestUnexpectedResult;
        try std.testing.expect(!processAlive(child_pid));
    }
}

/// A foreground call in a thread of its own, the way the agent loop runs a
/// tool call while the user types a slash command.
const ForegroundCall = struct {
    run: *subagents.Run,
    args: subagents.SubagentArgs,
    cancel: ?*tools.CancelSrc = null,
    result: ?subagents.ForegroundResult = null,
    err: ?anyerror = null,
    thread: ?std.Thread = null,

    fn main(self: *ForegroundCall) void {
        self.result = self.run.runForeground(self.args, self.cancel) catch |err| {
            self.err = err;
            return;
        };
    }

    fn start(self: *ForegroundCall) !void {
        self.thread = try std.Thread.spawn(.{}, main, .{self});
    }

    fn join(self: *ForegroundCall) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

/// Waits until the run holds a running job with this id and its child has
/// started.
fn waitForJob(run: *subagents.Run, harness: *Harness, id: []const u8, timeout_ms: i64) !*subagents.Job {
    const deadline = iog.unixMilli() + timeout_ms;
    while (true) {
        if (run.findJob(id)) |job| {
            if (harness.spawned()) return job;
        }
        if (iog.unixMilli() >= deadline) return error.TestUnexpectedResult;
        iog.sleepNs(5 * std.time.ns_per_ms) catch {};
    }
}

test "P20-A a foreground run detaches: the call returns, the child keeps working and bg_wait collects it" {
    // `/subagents-detach` (`slash-commands.js:704-736`): the package's
    // `control.detach()` hands the foreground child over to the background
    // without terminating it (`execution.js:491-535`).
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    var call: ForegroundCall = .{ .run = &run, .args = .{ .agent = "scout", .task = "a long task" } };
    try call.start();
    defer call.join();
    const job = try waitForJob(&run, &harness, "subagent-1", 10_000);
    // A foreground run is not a `bg_wait` target.
    try std.testing.expect(!job.isBackground());
    try std.testing.expectError(error.NotBackground, run.wait("subagent-1", 10));

    try std.testing.expect(run.detach("subagent-1"));
    call.join();
    const outcome = call.result orelse return error.TestUnexpectedResult;
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    // The tool call returned with the detach receipt, not an answer.
    try std.testing.expect(outcome.detached);
    try std.testing.expectEqualStrings("subagent-1", outcome.job_id);

    // The child was not terminated: the job runs on and is a `bg_wait` target.
    try std.testing.expect(job.isBackground());
    try std.testing.expectEqual(subagents.JobState.running, job.getState());
    // The child was not killed: a wait finds the job still working.
    const waited = try run.wait("subagent-1", 200);
    try std.testing.expect(waited.timed_out);
    try std.testing.expectEqual(subagents.JobState.running, waited.state);

    // A second detach finds nothing to detach, and the stop still works.
    try std.testing.expect(!run.detach("subagent-1"));
    try run.stop("subagent-1");
    const stopped = try run.wait("subagent-1", 10_000);
    try std.testing.expectEqual(subagents.JobState.canceled, stopped.state);
}

test "P20-A a run that cannot be detached says so" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    // A finished foreground run, a background run and an unknown id.
    const done = try run.runForeground(.{ .agent = "scout", .task = "quick" }, null);
    defer alloc.free(done.text);
    defer alloc.free(done.output);
    try std.testing.expect(!run.detach("subagent-1"));
    const background = try run.spawnBackground(.{ .agent = "scout", .task = "bg" });
    try std.testing.expect(!run.detach(background));
    try std.testing.expect(!run.detach("subagent-99"));
    _ = try run.wait(background, 10_000);

    // A run whose tool call was already cancelled stays attached and
    // abortable (`execution.js:491-493`).
    var silent: Harness = .{ .mode = .silent };
    var cancelled_run = subagents.Run.init(alloc, silent.spawner(), policy_hash);
    defer cancelled_run.deinit();
    var flag: CancelFlag = .{};
    var call: ForegroundCall = .{ .run = &cancelled_run, .args = .{ .agent = "scout", .task = "long" }, .cancel = &flag.cancel_src };
    try call.start();
    defer call.join();
    _ = try waitForJob(&cancelled_run, &silent, "subagent-1", 10_000);
    flag.canceled.store(true, .release);
    try std.testing.expect(!cancelled_run.detach("subagent-1"));
    call.join();
    const outcome = call.result orelse return error.TestUnexpectedResult;
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    try std.testing.expectEqual(subagents.JobState.canceled, outcome.state);
    try std.testing.expect(!outcome.detached);
}

test "P20-A the subagent tool answers a detached run with the detach receipt" {
    // The package's receipt for a user detach (`subagent-executor.js:3833`),
    // with the recovery pz has: `bg_wait` (pz carries neither `nonBlocking`
    // nor the `status` action).
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});

    const Caller = struct {
        run: *subagents.Run,
        text: ?[]u8 = null,
        is_err: bool = true,
        fn main(self: *@This()) void {
            var ctx: plugin.Ctx = .{ .alloc = std.testing.allocator, .subagents = self.run };
            var args = std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"agent\":\"scout\",\"task\":\"long\"}", .{}) catch return;
            defer args.deinit();
            var outcome = subagents.executeSubagent(&ctx, args.value) catch return;
            self.text = std.testing.allocator.dupe(u8, outcome.text) catch null;
            self.is_err = outcome.is_err;
            outcome.deinit(std.testing.allocator);
        }
    };
    var caller: Caller = .{ .run = &run };
    const thread = try std.Thread.spawn(.{}, Caller.main, .{&caller});
    var joined = false;
    defer if (!joined) thread.join();
    _ = try waitForJob(&run, &harness, "subagent-1", 10_000);
    try std.testing.expect(run.detach("subagent-1"));
    thread.join();
    joined = true;
    defer if (caller.text) |text| alloc.free(text);
    try std.testing.expect(!caller.is_err);
    try std.testing.expectEqualStrings(
        "Detached at user request: scout. The child continues independently. Wait for it with bg_wait({ id: \"subagent-1\" }) to recover the result; do not resume or launch a replacement while it remains detached.",
        caller.text orelse return error.TestUnexpectedResult,
    );
    try run.stop("subagent-1");
    _ = try run.wait("subagent-1", 10_000);
}

/// One lock site of the run model, called from a canceled task while the test holds its lock.
/// A site that fails records the error instead of stopping the test, so a red run names every
/// site that came back.
const LockProbe = struct {
    run: *subagents.Run,
    job: *subagents.Job,
    err: ?anyerror = null,

    fn addUsage(self: *LockProbe) void {
        self.job.addUsage(.{});
    }
    fn usageSnapshot(self: *LockProbe) void {
        _ = self.job.usageSnapshot();
    }
    fn usageReport(self: *LockProbe) void {
        _ = self.job.usageReport();
    }
    fn takeRuleVerdict(self: *LockProbe) void {
        _ = self.run.takeRuleVerdict();
    }
    fn snapshotJobs(self: *LockProbe) void {
        const jobs = self.run.snapshotJobs(std.testing.allocator) catch |err| {
            self.err = err;
            return;
        };
        std.testing.allocator.free(jobs);
    }
    fn findJob(self: *LockProbe) void {
        _ = self.run.findJob("subagent-1");
    }
    fn spawnCount(self: *LockProbe) void {
        _ = self.run.spawnCount();
    }
    fn activeAsync(self: *LockProbe) void {
        _ = self.run.activeAsync();
    }
    fn detach(self: *LockProbe) void {
        _ = self.run.detach("subagent-1");
    }
};

test "P3-lock subagents: a canceled task waits for each lock of the run model" {
    // Each of these sites takes a lock for a short section. One that gives up on a cancel goes on
    // with a made-up answer (no usage, no job, nothing to detach, out of memory) while the holder
    // changes what it reads.
    const lock_cancel = @import("../test/lock_cancel.zig");
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    var job: subagents.Job = .{
        .id = @constCast("subagent-1"),
        .agent_id = @constCast("scout"),
        .prompt = @constCast("task"),
        .request_id = @constCast("request-1"),
    };
    try run.jobs.append(alloc, &job);
    // The job lives on this stack, not in the run's allocator.
    defer run.jobs.clearRetainingCapacity();
    var probe: LockProbe = .{ .run = &run, .job = &job };
    const Site = struct { name: []const u8, mu: *std.Io.Mutex, call: *const fn (*LockProbe) void };
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(alloc);
    for ([_]Site{
        .{ .name = "Job.addUsage", .mu = &job.output_mu, .call = LockProbe.addUsage },
        .{ .name = "Job.usageSnapshot", .mu = &job.output_mu, .call = LockProbe.usageSnapshot },
        .{ .name = "Job.usageReport", .mu = &job.output_mu, .call = LockProbe.usageReport },
        .{ .name = "Run.takeRuleVerdict", .mu = &run.mu, .call = LockProbe.takeRuleVerdict },
        .{ .name = "Run.snapshotJobs", .mu = &run.mu, .call = LockProbe.snapshotJobs },
        .{ .name = "Run.findJob", .mu = &run.mu, .call = LockProbe.findJob },
        .{ .name = "Run.spawnCount", .mu = &run.mu, .call = LockProbe.spawnCount },
        .{ .name = "Run.activeAsync", .mu = &run.mu, .call = LockProbe.activeAsync },
        .{ .name = "Run.detach", .mu = &job.fg_mu, .call = LockProbe.detach },
    }) |site| {
        probe.err = null;
        const early = try lock_cancel.returnsWhileHeld(site.mu, Call.run, .{ site.call, &probe });
        try rows.print(alloc, "{s}: {s}{s}{s}\n", .{
            site.name,
            if (early) "returned while the lock was held" else "waited",
            if (probe.err != null) ", failed with " else "",
            if (probe.err) |err| @errorName(err) else "",
        });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Job.addUsage: waited
        \\Job.usageSnapshot: waited
        \\Job.usageReport: waited
        \\Run.takeRuleVerdict: waited
        \\Run.snapshotJobs: waited
        \\Run.findJob: waited
        \\Run.spawnCount: waited
        \\Run.activeAsync: waited
        \\Run.detach: waited
        \\"
    ).expectEqual(rows.items);
}

/// `lock_cancel.returnsWhileHeld` takes a comptime function; this one calls the site it is given.
const Call = struct {
    fn run(call: *const fn (*LockProbe) void, probe: *LockProbe) void {
        call(probe);
    }
};

/// Runs one `subagent` call on a run and returns the tool's outcome.
fn callTool(alloc: std.mem.Allocator, run: *subagents.Run, json: []const u8) !plugin.Outcome {
    var args = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer args.deinit();
    var ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = run };
    return subagents.executeSubagent(&ctx, args.value);
}

test "P20 a profile agent resolves: the child gets the body without frontmatter, the model and the thinking level" {
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    try dirs.write("agent/agents/deepseek-worker.md",
        \\---
        \\description: Writes the change
        \\model: acme/m2
        \\thinking: high
        \\---
        \\You are the worker.
    );
    var harness: Harness = .{ .mode = .echo_def };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{});

    // The definition's model and thinking level apply, the mode is the
    // package's default (`replace`), and the frontmatter is not in the prompt.
    var got = try callTool(alloc, &run, "{\"agent\":\"deepseek-worker\",\"task\":\"go\"}");
    defer got.deinit(alloc);
    try std.testing.expect(!got.is_err);
    try std.testing.expectEqualStrings("def|deepseek-worker|acme/m2|high|replace|You are the worker.", got.text);
    try std.testing.expectEqualStrings("You are the worker.", run.jobList()[0].system_prompt.?);

    // A model the call names wins, and then the agent's thinking default
    // does not apply: the model's own suffix decides.
    var named = try callTool(alloc, &run, "{\"agent\":\"deepseek-worker\",\"task\":\"go\",\"model\":\"other/m\"}");
    defer named.deinit(alloc);
    try std.testing.expect(!named.is_err);
    try std.testing.expectEqualStrings("def|deepseek-worker|other/m||replace|You are the worker.", named.text);
}

test "P20 an unknown agent is refused with the names that exist, and nothing starts" {
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{ "scout", "worker" });

    var refused = try callTool(alloc, &run, "{\"agent\":\"reviewer\",\"task\":\"go\"}");
    defer refused.deinit(alloc);
    try std.testing.expect(refused.is_err);
    try std.testing.expect(std.mem.startsWith(u8, refused.text, "Unknown agent: reviewer\n"));
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "Discovered agents:\n- scout (user)\n- worker (user)") != null);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "{\"action\":\"list\"}") != null);
    // No job, no spawn count, no child.
    try std.testing.expectEqual(@as(usize, 0), run.jobList().len);
    try std.testing.expectEqual(@as(u64, 0), run.spawnCount());
    try std.testing.expect(!harness.spawned());

    // A run with no directories refuses every name in words.
    var bare = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer bare.deinit();
    var none = try callTool(alloc, &bare, "{\"agent\":\"scout\",\"task\":\"go\"}");
    defer none.deinit(alloc);
    try std.testing.expect(none.is_err);
    try std.testing.expect(std.mem.indexOf(u8, none.text, "no agent definition directories") != null);
    try std.testing.expectEqual(@as(usize, 0), bare.jobList().len);
}

test "P20 {action:list} returns the agents, and no other action" {
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    try dirs.write("agent/agents/scout.md", "---\ndescription: Reads the tree\nmodel: acme/m2\n---\nYou are the scout.");
    try dirs.write("agent/agents/off.md", "---\ndisabled: true\n---\nbody");
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{});

    var listed = try callTool(alloc, &run, "{\"action\":\"list\"}");
    defer listed.deinit(alloc);
    try std.testing.expect(!listed.is_err);
    try std.testing.expectEqualStrings("Agents (name, scope, description, model):\n- scout (user): Reads the tree [model: acme/m2]", listed.text);
    var with_caps = try callTool(alloc, &run, "{\"action\":\"list\",\"capabilities\":true}");
    defer with_caps.deinit(alloc);
    try std.testing.expectEqualStrings(listed.text, with_caps.text);

    var other = try callTool(alloc, &run, "{\"action\":\"models\"}");
    defer other.deinit(alloc);
    try std.testing.expect(other.is_err);
    var mixed = try callTool(alloc, &run, "{\"action\":\"list\",\"id\":\"x\"}");
    defer mixed.deinit(alloc);
    try std.testing.expect(mixed.is_err);
    // An action next to a task is still the package's refusal of `action`.
    var with_task = try callTool(alloc, &run, "{\"agent\":\"scout\",\"task\":\"go\",\"action\":\"list\"}");
    defer with_task.deinit(alloc);
    try std.testing.expect(with_task.is_err);
    try std.testing.expect(std.mem.indexOf(u8, with_task.text, "`action` is not supported") != null);
    try std.testing.expectEqual(@as(usize, 0), run.jobList().len);
}

test "P20 a child whose stream ends before any frame fails with a code, never an empty prefix" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .exit_on_run };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    const outcome = try run.runForeground(.{ .agent = "scout", .task = "count" }, null);
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    defer if (outcome.err_msg) |message| alloc.free(message);
    try std.testing.expectEqual(subagents.JobState.err, outcome.state);
    const message = outcome.err_msg orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, message, "child_exited: the child agent closed its channel before it sent a result"));
    try std.testing.expect(!std.mem.startsWith(u8, message, ":"));
}

// A child is a process of its own: it never saw the parent's `--pi-profile`,
// so it ran in whatever profile its environment selected, with that
// profile's `models.json`, auth and tool names. The request now names the
// parent's profile, or that the parent is native.
test "P20 a child's request names the parent's pi profile, or that the parent is native" {
    var id = "j1".*;
    var agent_id = "scout".*;
    var prompt = "look".*;
    var request_id = "r1".*;
    var list = "read,grep".*;
    const job: subagents.Job = .{ .id = &id, .agent_id = &agent_id, .prompt = &prompt, .request_id = &request_id, .tools = &list };

    const in_dir = subagents.requestFor(.{ .dir = "/profiles/isolated" }, &job);
    try std.testing.expectEqualStrings("/profiles/isolated", in_dir.pi_profile orelse return error.TestUnexpectedResult);
    try std.testing.expect(!in_dir.native);
    try std.testing.expectEqualStrings("read,grep", in_dir.tools orelse return error.TestUnexpectedResult);

    const native = subagents.requestFor(.native, &job);
    try std.testing.expect(native.pi_profile == null);
    try std.testing.expect(native.native);

    const plain = subagents.requestFor(.default, &job);
    try std.testing.expect(plain.pi_profile == null);
    try std.testing.expect(!plain.native);
}

test "PZZ activity a new tool ends the text before it" {
    var job = subagents.Job{ .id = "", .agent_id = "", .prompt = "", .request_id = "" };
    job.updateLive(.{ .tool = "read", .detail = "a.zig", .tools = 1 });
    job.updateLive(.{ .tool = "grep", .detail = "needle", .tools = 2, .tokens = 900 });
    job.replying.store(true, .release);
    // Usage alone says nothing about the text.
    job.updateLive(.{ .tool = "grep", .detail = "needle", .tools = 2, .tokens = 950 });
    try std.testing.expect(job.replying.load(.acquire));
    job.updateLive(.{ .tool = "bash", .detail = "ls", .tools = 3, .tokens = 950 });
    try std.testing.expect(!job.replying.load(.acquire));
    job.updateLive(.{ .tool = "write", .detail = "b.zig", .tools = 4 });
    const now = job.liveCopy();
    try std.testing.expectEqual(@as(u32, 4), now.tools);
    try std.testing.expectEqual(@as(u64, 950), now.tokens);
    try std.testing.expectEqualStrings("write", now.tool.text());
    try std.testing.expectEqualStrings("b.zig", now.detail.text());
}

test "RETRY the wait before a retry is shown until it is over" {
    var job = subagents.Job{ .id = "", .agent_id = "", .prompt = "", .request_id = "" };
    job.replying.store(true, .release);
    job.updateLive(.{ .tool = rpc.Activity.retrying, .detail = "in 4s: busy" });
    try std.testing.expect(!job.replying.load(.acquire));
    try std.testing.expectEqualStrings("in 4s: busy", job.liveCopy().detail.text());
    job.updateLive(.{});
    try std.testing.expectEqualStrings("", job.liveCopy().tool.text());
    // Usage without a tool leaves the tool that runs alone.
    job.updateLive(.{ .tool = "read", .detail = "a.zig", .tools = 1 });
    job.updateLive(.{ .tokens = 5 });
    try std.testing.expectEqualStrings("read", job.liveCopy().tool.text());
}

test "PZZ activity a tool result carries the record its chat row is drawn from" {
    const alloc = std.testing.allocator;
    const agent_stat = @import("agent_stat.zig");
    var job = subagents.Job{
        .id = @constCast("subagent-4"),
        .agent_id = @constCast("scout"),
        .title = .from("Survey"),
        .prompt = "",
        .request_id = "",
        .started_ms = 1_000,
        .ended_ms = 73_400,
        .err_msg = @constCast("child_failed: no lane\nmore"),
        .live = .{ .tools = 2, .tokens = 1250 },
    };
    job.state.store(@backingInt(subagents.JobState.err), .release);
    const text = try agent_stat.json(alloc, &.{&job}, false);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "{\"agents\":[{\"agent\":\"scout\",\"id\":\"subagent-4\",\"title\":\"Survey\",\"state\":\"failed\",\"background\":false,\"model\":\"\"," ++
            "\"tool\":\"\",\"detail\":\"\",\"tools\":2,\"tokens\":1250,\"ms\":72400,\"err\":\"child_failed: no lane\"}],\"results\":[],\"workflows\":[],\"gave_up\":false}",
        text,
    );
}

test "PZZ fleet interrupting either bg_wait releases the snapshot and leaves the worker running" {
    const a = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(a, harness.spawner(), policy_hash);
    defer run.deinit();
    const id = try run.spawnBackground(.{ .agent = "scout", .task = "long" });
    var flag = CancelFlag{ .canceled = .init(true) };
    var ctx = plugin.Ctx{ .alloc = a, .subagents = &run, .cancel = &flag.cancel_src };
    for ([_][]const u8{ "{\"id\":\"subagent-1\",\"timeoutMs\":100}", "{\"all\":true,\"timeoutMs\":100}" }) |json| {
        const args = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer args.deinit();
        try std.testing.expectError(error.Canceled, subagents.executeBgWait(&ctx, args.value));
    }
    try std.testing.expectEqual(@as(u64, 1), run.activeAsync());
    const slice = try run.waitAll(1);
    defer a.free(slice.jobs);
    try std.testing.expect(slice.timed_out);
    try std.testing.expectEqual(@as(usize, 1), slice.jobs.len);
    try std.testing.expectEqualStrings(id, slice.jobs[0].id);
    try run.stop(id);
    flag.canceled.store(false, .release);
    const args = try std.json.parseFromSlice(std.json.Value, a, "{\"all\":true,\"timeoutMs\":5000}", .{});
    defer args.deinit();
    var result = try subagents.executeBgWait(&ctx, args.value);
    defer result.deinit(a);
    try std.testing.expectEqual(@as(u64, 0), run.activeAsync());
    run.stopAndJoin();
    try std.testing.expect(slice.jobs[0].thread == null);
}

test "PZZ fleet a steer that cannot fit on the wire leaves the worker running" {
    const a = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(a, harness.spawner(), policy_hash);
    defer run.deinit();
    const id = try run.spawnBackground(.{ .agent = "scout", .task = "keep listening" });
    const job = run.findJob(id) orelse return error.TestUnexpectedResult;
    const text = try a.alloc(u8, 600 * 1024);
    defer a.free(text);
    @memset(text, '"');
    try std.testing.expectError(error.FrameTooLarge, run.steer(id, text));
    try run.steer(id, "short");
    try std.testing.expect(try waitForOutput(job, a, "steer:short", 5000));
    try run.stop(id);
    try std.testing.expectEqual(subagents.JobState.canceled, (try run.wait(id, 5000)).state);
}

test "PZZ fleet waiting for all returns finished answers while other workers continue" {
    const a = std.testing.allocator;
    var harness = Harness{ .mode = .echo };
    var run = subagents.Run.init(a, harness.spawner(), policy_hash);
    defer run.deinit();
    var ctx = plugin.Ctx{ .alloc = a, .subagents = &run };
    const first = try run.spawnBackground(.{ .agent = "scout", .task = "first result" });
    try std.testing.expectEqual(subagents.JobState.done, (try run.wait(first, 5_000)).state);
    harness.mode = .mismatch;
    const second = try run.spawnBackground(.{ .agent = "worker", .task = "fails" });
    const failed = try run.wait(second, 5_000);
    try std.testing.expectEqual(subagents.JobState.err, failed.state);
    const reason = failed.job.err_msg orelse return error.MissingFailure;
    try std.testing.expect(reason.len > 0);
    harness.mode = .silent;
    const last = try run.spawnBackground(.{ .agent = "reviewer", .task = "running" });
    const partial = try std.json.parseFromSlice(std.json.Value, a, "{\"all\":true,\"timeoutMs\":20}", .{});
    defer partial.deinit();
    var view = try subagents.executeBgWait(&ctx, partial.value);
    defer view.deinit(a);
    try std.testing.expect(!view.is_err);
    try std.testing.expect(std.mem.indexOf(u8, view.text, last) != null);
    try std.testing.expect(std.mem.indexOf(u8, view.text, "echo:first result") != null);
    try std.testing.expect(std.mem.indexOf(u8, view.text, reason) != null);
    try std.testing.expectEqual(@as(u64, 1), run.activeAsync());
    try run.stop(last);
    try std.testing.expectEqual(subagents.JobState.canceled, (try run.wait(last, 5_000)).state);
    var all = try subagents.executeBgWait(&ctx, partial.value);
    defer all.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, all.text, "1 complete, 1 failed, 1 canceled") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.text, "echo:first result") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.text, reason) != null);
    for ([_][]const u8{ first, second, last }) |id| try std.testing.expect(std.mem.indexOf(u8, all.text, id) != null);

    const by_id = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":\"subagent-2\"}", .{});
    defer by_id.deinit();
    var failure = try subagents.executeBgWait(&ctx, by_id.value);
    defer failure.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, failure.text, reason) != null);
    try std.testing.expect(std.mem.indexOf(u8, failure.text, "echo:first result") == null);
}

test "PZZ fleet native worker schema declares the actual background default and controls" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, subagents.subagent_schema_json, .{});
    defer parsed.deinit();
    const fields = parsed.value.object.get("properties").?.object;
    // `maxRuntimeMs` is taken as another name of `timeoutMs`, and the model is told one name.
    for (subagents.supported_subagent_fields) |field|
        try std.testing.expectEqual(!std.mem.eql(u8, field, "maxRuntimeMs"), fields.contains(field));
    try std.testing.expect(!fields.contains("workflowScript"));
    try std.testing.expect(std.mem.indexOf(u8, fields.get("async").?.object.get("description").?.string, "default false") != null);
    const waiter = try std.json.parseFromSlice(std.json.Value, a, subagents.bg_wait_schema_json, .{});
    defer waiter.deinit();
    const controls = waiter.value.object.get("properties").?.object;
    try std.testing.expectEqual(subagents.supported_bg_wait_fields.len, controls.count());
    for (subagents.supported_bg_wait_fields) |field| try std.testing.expect(controls.contains(field));
    try std.testing.expect(std.mem.indexOf(u8, subagents.bg_wait_description, "nonBlocking") == null);
}

test "PZZ fleet timeout arguments reject fractional and out of range numbers before conversion" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "1.9", "1800001", "1e90" }) |number| {
        const args = try std.fmt.allocPrint(a, "{{\"agent\":\"scout\",\"task\":\"read\",\"timeoutMs\":{s}}}", .{number});
        defer a.free(args);
        const obj = try std.json.parseFromSlice(std.json.Value, a, args, .{});
        defer obj.deinit();
        try std.testing.expectError(error.InvalidArgs, subagents.parseSubagentArgs(obj.value));
        try std.testing.expectError(error.InvalidArgs, subagents.parseBgWaitArgs(obj.value));
    }
}

// ---------------------------------------------------------------------------
// PZZ-24: `worktree: true`, the core path. A child runs in its own git
// worktree on a new branch from the parent's HEAD, the result names the
// branch, the commits and the files, nothing is merged, and the parent's
// working directory is never touched.
// ---------------------------------------------------------------------------

/// One `git` call for the fixture and its checks.
fn gitRun(alloc: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .create_no_window = true,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    switch (ran.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("git {s} in {s} failed:\n{s}\n", .{ argv[1], dir, ran.stderr });
    return error.TestGitFailed;
}

/// `git`'s trimmed answer for the fixture's own checks.
fn gitOut(alloc: std.mem.Allocator, dir: []const u8, argv: []const []const u8) ![]u8 {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .create_no_window = true,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    return alloc.dupe(u8, std.mem.trim(u8, ran.stdout, " \t\r\n"));
}

/// A repository with one commit on `main`.
fn initWorktreeRepo(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, root: []const u8) !void {
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "fixture\n" });
    try gitRun(alloc, root, &.{ "git", "init", "-q", "-b", "main" });
    try gitRun(alloc, root, &.{ "git", "config", "user.email", "pz@example.invalid" });
    try gitRun(alloc, root, &.{ "git", "config", "user.name", "pz test" });
    try gitRun(alloc, root, &.{ "git", "config", "commit.gpgsign", "false" });
    try gitRun(alloc, root, &.{ "git", "add", "-A" });
    try gitRun(alloc, root, &.{ "git", "commit", "-q", "-m", "init" });
}

/// One file of the fixture as it is on disk.
fn readFixture(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return iog.readFileAllocHandle(alloc, file, 1 << 20);
}

/// Runs one `bg_wait` call on a run and returns the tool's outcome.
fn callWait(alloc: std.mem.Allocator, run: *subagents.Run, json: []const u8) !plugin.Outcome {
    var args = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer args.deinit();
    var ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = run };
    return subagents.executeBgWait(&ctx, args.value);
}

test "PZZ-24 two worktree subagents edit the same file, both answer whole and the parent stays untouched" {
    const path_guard = @import("tools/path_guard.zig");
    const a = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initWorktreeRepo(a, &tmp, root);
    const head = try gitOut(a, root, &.{ "git", "rev-parse", "HEAD" });
    defer a.free(head);

    // The build names the harness relative to the source tree, and this test
    // leaves it. pz names its own binary with an absolute path.
    const exe = try iog.realpathAlloc(a, iog.cwd(), @import("build_options").agent_child_harness_path);
    defer a.free(exe);
    var harness: Harness = .{ .mode = .edit, .exe = exe };
    var run = subagents.Run.init(a, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    // Both children are started before either answers: they work at the same
    // time, each in its own worktree, and both change `shared.txt`.
    var first = try callTool(a, &run, "{\"agent\":\"scout\",\"task\":\"kid a\",\"async\":true,\"worktree\":true}");
    defer first.deinit(a);
    try std.testing.expect(!first.is_err);
    var second = try callTool(a, &run, "{\"agent\":\"scout\",\"task\":\"kid b\",\"async\":true,\"worktree\":true}");
    defer second.deinit(a);
    try std.testing.expect(!second.is_err);

    const ids = [_][]const u8{ "subagent-1", "subagent-2" };
    const tasks = [_][]const u8{ "kid a", "kid b" };
    for (ids, tasks) |id, task| {
        const json = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"timeoutMs\":30000}}", .{id});
        defer a.free(json);
        var waited = try callWait(a, &run, json);
        defer waited.deinit(a);
        try std.testing.expect(!waited.is_err);
        const text = waited.text;

        // Compare the whole result block: this child's own whole answer, its
        // worktree and branch off the parent's HEAD, its commit and its file.
        // Only the leading wait duration is variable, so it is not part of the
        // result block under test.
        const wt_path = try std.fmt.allocPrint(a, "{s}/.worktrees/{s}", .{ root, id });
        defer a.free(wt_path);
        const short = try gitOut(a, wt_path, &.{ "git", "rev-parse", "--short", "HEAD" });
        defer a.free(short);
        const expected = try std.fmt.allocPrint(
            a,
            "\n\nscout [{s}] complete\n\nWorktree: {s} ({s})\nBranch: worktree/{s} (from {s})\nWorktree kept: it has changes (nothing was merged).\nCommits: {s} child: {s}\nFiles: shared.txt\nedited:{s}",
            .{ id, id, wt_path, id, head, short, task, task },
        );
        defer a.free(expected);
        const result_at = std.mem.indexOf(u8, text, "\n\nscout ") orelse return error.MissingWaitResult;
        try std.testing.expectEqualStrings(expected, text[result_at..]);

        // The same path in this child's worktree holds this child's edit whole.
        const shared = try std.fmt.allocPrint(a, "{s}/.worktrees/{s}/shared.txt", .{ root, id });
        defer a.free(shared);
        const content = try readFixture(a, shared);
        defer a.free(content);
        try std.testing.expectEqualStrings(task, content);
    }

    // The parent's working directory was never touched: no `shared.txt`, the
    // same HEAD, the same single commit, no tracked change, and two branches
    // that were never merged.
    const parent_shared = try std.fmt.allocPrint(a, "{s}/shared.txt", .{root});
    defer a.free(parent_shared);
    try std.testing.expect(!iog.pathExistsAbsolute(parent_shared));
    const parent_head = try gitOut(a, root, &.{ "git", "rev-parse", "HEAD" });
    defer a.free(parent_head);
    try std.testing.expectEqualStrings(head, parent_head);
    const count = try gitOut(a, root, &.{ "git", "rev-list", "--count", "HEAD" });
    defer a.free(count);
    try std.testing.expectEqualStrings("1", count);
    const tracked = try gitOut(a, root, &.{ "git", "diff", "--name-only", "HEAD" });
    defer a.free(tracked);
    try std.testing.expectEqualStrings("", tracked);
    // `for-each-ref` names the two branches without `git branch`'s `*`/`+`
    // checkout markers, so the two child branches are compared exactly.
    const branches = try gitOut(a, root, &.{ "git", "for-each-ref", "--format=%(refname:short)", "refs/heads/worktree" });
    defer a.free(branches);
    try std.testing.expectEqualStrings("worktree/subagent-1\nworktree/subagent-2", branches);
    // Each branch holds its own child's commit and is not merged into the
    // parent: the child's commit is the only commit `HEAD..branch` names.
    for (ids, tasks) |id, task| {
        const range = try std.fmt.allocPrint(a, "HEAD..worktree/{s}", .{id});
        defer a.free(range);
        const unmerged = try gitOut(a, root, &.{ "git", "log", "--format=%s", range });
        defer a.free(unmerged);
        const subject = try std.fmt.allocPrint(a, "child: {s}", .{task});
        defer a.free(subject);
        try std.testing.expectEqualStrings(subject, unmerged);
    }
}

test "PZZ-24 worktree: true branches from the parent's HEAD and removes a worktree the child left clean" {
    const path_guard = @import("tools/path_guard.zig");
    const a = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    try initWorktreeRepo(a, &tmp, root);
    const head = try gitOut(a, root, &.{ "git", "rev-parse", "HEAD" });
    defer a.free(head);

    const exe = try iog.realpathAlloc(a, iog.cwd(), @import("build_options").agent_child_harness_path);
    defer a.free(exe);
    var harness: Harness = .{ .mode = .echo, .exe = exe };
    var run = subagents.Run.init(a, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});
    var cwd = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    var got = try callTool(a, &run, "{\"agent\":\"scout\",\"task\":\"quick\",\"worktree\":true}");
    defer got.deinit(a);
    try std.testing.expect(!got.is_err);

    // The child's answer, then the worktree it ran in: the branch is off the
    // parent's HEAD, the child changed nothing, so the worktree is removed and
    // its branch deleted. Nothing was merged.
    const wt_path = try std.fmt.allocPrint(a, "{s}/.worktrees/subagent-1", .{root});
    defer a.free(wt_path);
    const expected = try std.fmt.allocPrint(a, "echo:quick\n\nWorktree: subagent-1 ({s})\nBranch: worktree/subagent-1 (from {s})\nWorktree removed: it had no changes.\nCommits: none\nFiles: none", .{ wt_path, head });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, got.text);

    try std.testing.expect(!iog.pathExistsAbsolute(wt_path));
    const branch = try gitOut(a, root, &.{ "git", "branch", "--list", "worktree/subagent-1" });
    defer a.free(branch);
    try std.testing.expectEqualStrings("", branch);
    const parent_head = try gitOut(a, root, &.{ "git", "rev-parse", "HEAD" });
    defer a.free(parent_head);
    try std.testing.expectEqualStrings(head, parent_head);
}

/// A `worktree: true` fixture: a repository, a run that works in it and a child
/// harness that is found from any directory. The test itself changes none.
const Kids = struct {
    a: std.mem.Allocator = std.testing.allocator,
    dirs: agent_defs.TestDirs,
    tmp: std.testing.TmpDir,
    root: []u8,
    exe: []u8,
    harness: Harness,
    run: subagents.Run,

    fn init(self: *Kids, mode: rpc.ChildMode) !void {
        self.a = std.testing.allocator;
        self.dirs = try agent_defs.TestDirs.init();
        errdefer self.dirs.deinit();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = try iog.realpathAlloc(self.a, self.tmp.dir, ".");
        errdefer self.a.free(self.root);
        self.exe = try iog.realpathAlloc(self.a, iog.cwd(), @import("build_options").agent_child_harness_path);
        errdefer self.a.free(self.exe);
        try initWorktreeRepo(self.a, &self.tmp, self.root);
        self.harness = .{ .mode = mode, .exe = self.exe };
        self.run = subagents.Run.init(self.a, self.harness.spawner(), policy_hash);
        errdefer self.run.deinit();
        self.run.workdir = self.root;
        try self.dirs.useFor(&self.run, &.{"scout"});
    }

    fn deinit(self: *Kids) void {
        self.run.deinit();
        self.a.free(self.exe);
        self.a.free(self.root);
        self.tmp.cleanup();
        self.dirs.deinit();
    }

    fn expectGit(self: *Kids, argv: []const []const u8, want: []const u8) !void {
        const got = try gitOut(self.a, self.root, argv);
        defer self.a.free(got);
        try std.testing.expectEqualStrings(want, got);
    }

    const kid_branches = [_][]const u8{ "git", "for-each-ref", "--format=%(refname:short)", "refs/heads/worktree" };
};

test "PZZ-24 worktrees and branches an earlier session kept do not block new ones" {
    var kids: Kids = undefined;
    try kids.init(.edit);
    defer kids.deinit();
    // Every session counts its agents from 1, and a worktree with work stays.
    // The second name is free as a folder and taken as a branch.
    try gitRun(kids.a, kids.root, &.{ "git", "worktree", "add", "-q", "-b", "worktree/subagent-1", ".worktrees/subagent-1" });
    try gitRun(kids.a, kids.root, &.{ "git", "branch", "worktree/subagent-1-2" });

    var got = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"new work\",\"worktree\":true}");
    defer got.deinit(kids.a);
    errdefer std.debug.print("got: {s}\n", .{got.text});
    try std.testing.expect(!got.is_err);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "\nBranch: worktree/subagent-1-3 (from ") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "child: new work\nFiles: shared.txt") != null);
    try kids.expectGit(&Kids.kid_branches, "worktree/subagent-1\nworktree/subagent-1-2\nworktree/subagent-1-3");
}

test "PZZ-24 the run stays usable while git makes a worktree" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // The hook is a shell script.
    var kids: Kids = undefined;
    try kids.init(.echo);
    defer kids.deinit();
    // A checkout that takes as long as the test wants, and 10 seconds at most.
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".git/hooks/post-checkout", .data = "#!/bin/sh\n" ++
        "d=$(git rev-parse --path-format=absolute --git-common-dir)\ntouch \"$d/started\"\n" ++
        "i=0; while [ ! -e \"$d/go\" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done\n" });
    try gitRun(kids.a, kids.root, &.{ "chmod", "+x", ".git/hooks/post-checkout" });
    const started = try std.fmt.allocPrint(kids.a, "{s}/.git/started", .{kids.root});
    defer kids.a.free(started);

    const Caller = struct {
        fn work(k: *Kids, out: *anyerror!plugin.Outcome) void {
            out.* = callTool(k.a, &k.run, "{\"agent\":\"scout\",\"task\":\"slow\",\"worktree\":true}");
        }
    };
    var out: anyerror!plugin.Outcome = undefined;
    const thread = try std.Thread.spawn(.{}, Caller.work, .{ &kids, &out });
    var waited: usize = 0;
    while (!iog.pathExistsAbsolute(started) and waited < 1000) : (waited += 1) iog.sleepNs(10 * std.time.ns_per_ms) catch {};
    // The screen takes this lock for every frame.
    const free = kids.run.mu.tryLock();
    if (free) kids.run.mu.unlock(iog.get());
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".git/go", .data = "" });
    thread.join();
    var got = try out;
    defer got.deinit(kids.a);
    try std.testing.expect(iog.pathExistsAbsolute(started));
    try std.testing.expect(free);
    try std.testing.expect(!got.is_err);
}

test "PZZ-24 each refused worktree keeps its own reason" {
    var kids: Kids = undefined;
    try kids.init(.echo);
    defer kids.deinit();
    const args = subagents.SubagentArgs{ .agent = "scout", .task = "x", .worktree = true };
    const empty = try std.fmt.allocPrint(kids.a, "{s}/empty", .{kids.root});
    defer kids.a.free(empty);
    try gitRun(kids.a, kids.root, &.{ "git", "init", "-q", empty });
    const gone = try std.fmt.allocPrint(kids.a, "{s}/gone", .{kids.root});
    defer kids.a.free(gone);
    // Calls of one reply run beside each other: both are refused before either
    // answer is written.
    const reasons = [_][]const u8{ "the repository has no commits yet", "not inside a git repository" };
    var errs: [2]anyerror = undefined;
    for (&errs, [_][]const u8{ empty, gone }) |*err, dir| {
        kids.run.workdir = dir;
        err.* = if (kids.run.spawnBackground(args)) |_| error.Started else |e| e;
    }
    for (errs, reasons) |err, why| {
        const text = try subagents.launchFailureText(kids.a, &kids.run, err, "did not start", null);
        defer kids.a.free(text);
        const want = try std.fmt.allocPrint(kids.a, "subagent: `worktree: true` was refused: {s}.", .{why});
        defer kids.a.free(want);
        try std.testing.expectEqualStrings(want, text);
    }
    try std.testing.expectEqual(@as(u64, 0), kids.run.spawnCount());
}

test "PZZ-24 a launch that is refused leaves no worktree and no branch" {
    const Deny = struct {
        fn no(_: ?*const anyopaque, _: []const u8) bool {
            return false;
        }
    };
    var kids: Kids = undefined;
    try kids.init(.echo);
    defer kids.deinit();
    const call = "{\"agent\":\"scout\",\"task\":\"x\",\"async\":true,\"worktree\":true}";
    for (0..3) |why| {
        kids.run.gate = if (why == 0) .{ .allows_fn = Deny.no } else null;
        kids.run.max_spawns = if (why == 1) 0 else null;
        kids.run.max_active_async = if (why == 2) 0 else null;
        var got = try callTool(kids.a, &kids.run, call);
        defer got.deinit(kids.a);
        try std.testing.expect(got.is_err);
        try kids.expectGit(&Kids.kid_branches, "");
        try kids.expectGit(&.{ "git", "status", "--porcelain" }, "");
    }
    try std.testing.expectEqual(@as(u64, 0), kids.run.spawnCount());
}

test "PZZ-24 a long list of files and commits is cut in the answer and counted" {
    const worktree = @import("worktree.zig");
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const files = try s.alloc([]u8, 5000);
    for (files, 0..) |*file, i| file.* = try std.fmt.allocPrint(s, "node_modules/pkg/file-{d:0>4}.js", .{i});
    const commits = try s.alloc(worktree.Commit, 300);
    for (commits, 0..) |*commit, i| commit.* = .{ .short = try s.dupe(u8, "abcdef0"), .subject = try std.fmt.allocPrint(s, "step {d}", .{i}) };
    const job = subagents.Job{
        .id = "",
        .agent_id = "",
        .prompt = "",
        .request_id = "",
        .timeout_ms = 1,
        .background = false,
        .started_ms = 0,
        .wt_child = .{ .name = try s.dupe(u8, "k"), .path = try s.dupe(u8, "/p"), .branch = try s.dupe(u8, "worktree/k"), .base = try s.dupe(u8, "0") },
        .wt_settled = .{ .kept = true, .commits = commits, .files = files },
    };
    const text = try subagents.worktreeReport(s, &job);
    try std.testing.expect(text.len < 8 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, text, "file-0000.js, ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, " and 4900 more") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, " and 250 more") != null);
}

// ---------------------------------------------------------------------------
// PZZ-25: how a worktree ends. Work stays and is listed however its child
// ended, a worktree without work goes, and a refusal or a gap is said in words.
// ---------------------------------------------------------------------------

/// Waits until the file is there. The child writes it, so the child works.
fn waitForFile(path: []const u8) !void {
    var waited: usize = 0;
    while (!iog.pathExistsAbsolute(path)) : (waited += 1) {
        if (waited == 2000) return error.ChildWroteNothing;
        iog.sleepNs(10 * std.time.ns_per_ms) catch {};
    }
}

/// What `/worktree-list` says in `root`.
fn worktreeList(alloc: std.mem.Allocator, root: []const u8) ![]u8 {
    const worktree = @import("worktree.zig");
    var host = worktree.Host.init(alloc, worktree.system_runner);
    defer host.deinit();
    var repo = try worktree.openAt(&host, root);
    defer repo.deinit();
    const reply = try worktree.runIn(alloc, &host, &repo, .worktree_list, "");
    errdefer alloc.free(reply.text);
    try std.testing.expect(reply.ok);
    return reply.text;
}

fn expectHas(text: []const u8, part: []const u8) !void {
    errdefer std.debug.print("no \"{s}\" in:\n{s}\n", .{ part, text });
    try std.testing.expect(std.mem.indexOf(u8, text, part) != null);
}

/// The folder `.worktrees/<id>` of a fixture, and the file a child left there.
const Left = struct {
    dir: []u8,
    file: []u8,

    fn init(kids: *Kids, id: []const u8) !Left {
        const dir = try std.fmt.allocPrint(kids.a, "{s}/.worktrees/{s}", .{ kids.root, id });
        errdefer kids.a.free(dir);
        return .{ .dir = dir, .file = try std.fmt.allocPrint(kids.a, "{s}/shared.txt", .{dir}) };
    }

    fn deinit(self: Left, kids: *Kids) void {
        kids.a.free(self.dir);
        kids.a.free(self.file);
    }

    /// The work is on disk as the child wrote it, and `/worktree-list` has it.
    fn expectKept(self: Left, kids: *Kids, content: []const u8) !void {
        const got = try readFixture(kids.a, self.file);
        defer kids.a.free(got);
        try std.testing.expectEqualStrings(content, got);
        const listed = try worktreeList(kids.a, kids.root);
        defer kids.a.free(listed);
        try expectHas(listed, self.dir);
    }

    fn expectGone(self: Left, kids: *Kids) !void {
        try std.testing.expect(!iog.pathExistsAbsolute(self.dir));
        const listed = try worktreeList(kids.a, kids.root);
        defer kids.a.free(listed);
        try std.testing.expect(std.mem.indexOf(u8, listed, self.dir) == null);
        try kids.expectGit(&Kids.kid_branches, "");
    }
};

test "PZZ-25 an aborted child's work stays and is listed, and a clean worktree is removed" {
    const Turn = struct {
        fn work(kids: *Kids, json: []const u8, cancel: *CancelFlag, out: *anyerror!plugin.Outcome) void {
            out.* = call(kids, json, cancel);
        }
        fn call(kids: *Kids, json: []const u8, cancel: *CancelFlag) !plugin.Outcome {
            var args = try std.json.parseFromSlice(std.json.Value, kids.a, json, .{});
            defer args.deinit();
            var ctx: plugin.Ctx = .{ .alloc = kids.a, .subagents = &kids.run, .cancel = &cancel.cancel_src };
            return subagents.executeSubagent(&ctx, args.value);
        }
    };
    const How = enum { esc, stop, quit };
    for ([_]How{ .esc, .stop, .quit }) |how| for ([_]bool{ true, false }) |writes| {
        var kids: Kids = undefined;
        try kids.init(.scripted);
        defer kids.deinit();
        const left = try Left.init(&kids, "subagent-1");
        defer left.deinit(&kids);
        const task: []const u8 = if (writes) "WRITE HANG" else "HANG";
        const json = try std.fmt.allocPrint(kids.a, "{{\"agent\":\"scout\",\"task\":\"{s}\",\"worktree\":true,\"async\":{}}}", .{ task, how != .esc });
        defer kids.a.free(json);

        const text = switch (how) {
            // Esc in the turn that waits for the agent.
            .esc => blk: {
                var cancel = CancelFlag{};
                var out: anyerror!plugin.Outcome = undefined;
                const thread = try std.Thread.spawn(.{}, Turn.work, .{ &kids, json, &cancel, &out });
                const wrote = waitForFile(if (writes) left.file else left.dir);
                cancel.canceled.store(true, .release);
                thread.join();
                const got = try out;
                errdefer got.deinit(kids.a);
                try wrote;
                try std.testing.expect(got.is_err);
                try expectHas(got.text, "was stopped before it answered");
                break :blk got;
            },
            .stop, .quit => blk: {
                var started = try callTool(kids.a, &kids.run, json);
                defer started.deinit(kids.a);
                try std.testing.expect(!started.is_err);
                if (writes) try waitForFile(left.file);
                if (how == .stop) try kids.run.stop("subagent-1") else kids.run.stopAndJoin();
                const got = try callWait(kids.a, &kids.run, "{\"id\":\"subagent-1\",\"timeoutMs\":30000}");
                errdefer got.deinit(kids.a);
                try expectHas(got.text, "scout [subagent-1] canceled");
                break :blk got;
            },
        };
        var got = text;
        defer got.deinit(kids.a);
        errdefer std.debug.print("after {s}, {s}:\n{s}\n", .{ @tagName(how), task, got.text });
        try expectHas(got.text, left.dir);
        if (writes) {
            try expectHas(got.text, "\nWorktree kept: it has changes (nothing was merged).\nCommits: none\nFiles: shared.txt");
            try left.expectKept(&kids, task);
        } else {
            try expectHas(got.text, "\nWorktree removed: it had no changes.");
            try left.expectGone(&kids);
        }
    };
}

test "PZZ-25 a crashed child's work stays and is listed, and a clean worktree is removed" {
    var kids: Kids = undefined;
    try kids.init(.scripted);
    defer kids.deinit();
    const clean = try Left.init(&kids, "subagent-1");
    defer clean.deinit(&kids);
    var nothing = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"DIE\",\"worktree\":true}");
    defer nothing.deinit(kids.a);
    try std.testing.expect(nothing.is_err);
    try expectHas(nothing.text, "child_exited");
    try expectHas(nothing.text, "\nWorktree removed: it had no changes.");
    try clean.expectGone(&kids);

    const dirty = try Left.init(&kids, "subagent-2");
    defer dirty.deinit(&kids);
    var got = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"WRITE DIE\",\"worktree\":true}");
    defer got.deinit(kids.a);
    try std.testing.expect(got.is_err);
    try expectHas(got.text, "child_exited");
    try expectHas(got.text, "\nWorktree kept: it has changes (nothing was merged).\nCommits: none\nFiles: shared.txt");
    try dirty.expectKept(&kids, "WRITE DIE");
}

test "PZZ-25 what a killed pz leaves is listed by the next session, which works beside it" {
    const worktree = @import("worktree.zig");
    var kids: Kids = undefined;
    try kids.init(.scripted);
    defer kids.deinit();
    const left = try Left.init(&kids, "subagent-1");
    defer left.deinit(&kids);
    var started = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"WRITE HANG\",\"worktree\":true,\"async\":true}");
    defer started.deinit(kids.a);
    try std.testing.expect(!started.is_err);
    try waitForFile(left.file);

    // Nothing has settled: the repository is as a killed pz leaves it. The next
    // session knows only what is on disk.
    try left.expectKept(&kids, "WRITE HANG");
    var next = subagents.Run.init(kids.a, kids.harness.spawner(), policy_hash);
    defer next.deinit();
    next.workdir = kids.root;
    try kids.dirs.useFor(&next, &.{"scout"});
    var got = try callTool(kids.a, &next, "{\"agent\":\"scout\",\"task\":\"SAY:done\",\"worktree\":true}");
    defer got.deinit(kids.a);
    try std.testing.expect(!got.is_err);
    try expectHas(got.text, "done\n\nWorktree: subagent-1-2 (");
    try expectHas(got.text, "\nWorktree removed: it had no changes.");
    try left.expectKept(&kids, "WRITE HANG");

    // The person cannot remove it by mistake either.
    var host = worktree.Host.init(kids.a, worktree.system_runner);
    defer host.deinit();
    var repo = try worktree.openAt(&host, kids.root);
    defer repo.deinit();
    const refused = try worktree.runIn(kids.a, &host, &repo, .worktree_destroy, "subagent-1");
    defer kids.a.free(refused.text);
    try std.testing.expect(!refused.ok);
    try expectHas(refused.text, "has 1 uncommitted change(s)");
    try left.expectKept(&kids, "WRITE HANG");
}

test "PZZ-25 worktree: true outside a git repository is refused in plain words and starts nothing" {
    const a = std.testing.allocator;
    // The test directory lies in pz's own repository, so this one does not.
    var env = try iog.environMap(a);
    defer env.deinit();
    const base = env.get("TMPDIR") orelse env.get("TEMP") orelse "/tmp";
    var seed: [8]u8 = undefined;
    iog.randomBytes(&seed);
    const dir = try std.fmt.allocPrint(a, "{s}/pz-no-repo-{x}", .{ base, std.mem.readInt(u64, &seed, .little) });
    defer a.free(dir);
    try iog.makePath(iog.cwd(), dir);
    defer std.Io.Dir.cwd().deleteTree(iog.get(), dir) catch {};

    var kids: Kids = undefined;
    try kids.init(.echo);
    defer kids.deinit();
    kids.run.workdir = dir;
    for ([_][]const u8{
        "{\"agent\":\"scout\",\"task\":\"x\",\"worktree\":true}",
        "{\"agent\":\"scout\",\"task\":\"x\",\"worktree\":true,\"async\":true}",
    }) |json| {
        var got = try callTool(a, &kids.run, json);
        defer got.deinit(a);
        try std.testing.expect(got.is_err);
        try std.testing.expectEqualStrings("subagent: `worktree: true` was refused: not inside a git repository.", got.text);
    }
    try std.testing.expectEqual(@as(u64, 0), kids.run.spawnCount());
    try std.testing.expect(!kids.harness.spawned());
    var opened = try std.Io.Dir.openDirAbsolute(iog.get(), dir, .{ .iterate = true });
    defer opened.close(iog.get());
    var it = opened.iterate();
    try std.testing.expect((try it.next(iog.get())) == null);

    // Without the option the same agent runs there.
    var plain = try callTool(a, &kids.run, "{\"agent\":\"scout\",\"task\":\"x\"}");
    defer plain.deinit(a);
    try std.testing.expectEqualStrings("echo:x", plain.text);
}

test "PZZ-25 the result says that the parent's uncommitted files are not in the worktree" {
    var kids: Kids = undefined;
    try kids.init(.edit);
    defer kids.deinit();
    // Git can be told to keep quiet about new files. They are missing all the same.
    try gitRun(kids.a, kids.root, &.{ "git", "config", "status.showUntrackedFiles", "no" });
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "changed\n" });
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = "new.txt", .data = "new\n" });

    var got = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"w\",\"worktree\":true}");
    defer got.deinit(kids.a);
    try std.testing.expect(!got.is_err);
    const line = "\nParent had 2 uncommitted path(s); those changes are not in the worktree.";
    try expectHas(got.text, "\nFiles: shared.txt" ++ line);
    try std.testing.expect(std.mem.endsWith(u8, got.text, line));
    // And it is so: the child's copy has neither, and the parent still has both.
    try kids.expectGit(&.{ "git", "-C", ".worktrees/subagent-1", "ls-files", "--cached", "--others" }, "base.txt\nshared.txt");
    const copy = try std.fmt.allocPrint(kids.a, "{s}/.worktrees/subagent-1/base.txt", .{kids.root});
    defer kids.a.free(copy);
    const content = try readFixture(kids.a, copy);
    defer kids.a.free(content);
    try std.testing.expectEqualStrings("fixture\n", content);
    try kids.expectGit(&.{ "git", "diff", "--name-only" }, "base.txt");

    // A background agent says it too, where its answer is collected.
    var started = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"b\",\"worktree\":true,\"async\":true}");
    defer started.deinit(kids.a);
    var waited = try callWait(kids.a, &kids.run, "{\"id\":\"subagent-2\",\"timeoutMs\":30000}");
    defer waited.deinit(kids.a);
    try expectHas(waited.text, line);
}

test "PZZ-25 a kept worktree does not show in the parent's status and is not added with it" {
    var kids: Kids = undefined;
    try kids.init(.edit);
    defer kids.deinit();
    // The person's own rules stay, also without a line end after the last one.
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".git/info/exclude", .data = "*.mine" });
    for (0..2) |_| {
        var got = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"w\",\"worktree\":true}");
        defer got.deinit(kids.a);
        try std.testing.expect(!got.is_err);
        try expectHas(got.text, "\nWorktree kept: ");
    }
    try kids.expectGit(&.{ "git", "status", "--porcelain" }, "");
    try gitRun(kids.a, kids.root, &.{ "git", "add", "-A" });
    try kids.expectGit(&.{ "git", "diff", "--cached", "--name-only" }, "");
    // The child's own new files are seen in its worktree.
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".worktrees/subagent-1/more.txt", .data = "x\n" });
    try kids.expectGit(&.{ "git", "-C", ".worktrees/subagent-1", "status", "--porcelain" }, "?? more.txt");
    // Something else the person keeps there is still theirs to add.
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".worktrees/notes.txt", .data = "x\n" });
    try kids.expectGit(&.{ "git", "ls-files", "--others", "--exclude-standard" }, ".worktrees/notes.txt");
    const path = try std.fmt.allocPrint(kids.a, "{s}/.git/info/exclude", .{kids.root});
    defer kids.a.free(path);
    const rules = try readFixture(kids.a, path);
    defer kids.a.free(rules);
    try std.testing.expectEqualStrings("*.mine\n/.worktrees/subagent-*/\n", rules);
}

test "PZZ-25 a repository that ignores the worktrees keeps its exclude file as it is" {
    var kids: Kids = undefined;
    try kids.init(.echo);
    defer kids.deinit();
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".gitignore", .data = ".worktrees/\n" });
    try kids.tmp.dir.writeFile(iog.get(), .{ .sub_path = ".git/info/exclude", .data = "*.mine\n" });
    var got = try callTool(kids.a, &kids.run, "{\"agent\":\"scout\",\"task\":\"w\",\"worktree\":true}");
    defer got.deinit(kids.a);
    try std.testing.expect(!got.is_err);
    const path = try std.fmt.allocPrint(kids.a, "{s}/.git/info/exclude", .{kids.root});
    defer kids.a.free(path);
    const rules = try readFixture(kids.a, path);
    defer kids.a.free(rules);
    try std.testing.expectEqualStrings("*.mine\n", rules);
}
