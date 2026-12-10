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
/// `action`, `capabilities` and `id` for `{action:"list"}` and
/// `{action:"status"}`.
const package_subagent_fields = [_][]const u8{
    "agent", "task", "action", "capabilities", "id", "model", "async", "timeoutMs", "maxRuntimeMs",
    "toolBudget", "usageBudget", "checkpointBeforeDeadlineMs",
};

/// The fields of pz's `bg_wait` schema (`supported_bg_wait_fields`).
const package_bg_wait_fields = [_][]const u8{ "id", "all", "timeoutMs" };

/// A spawner that starts pz's child-agent test harness, so the run model
/// can be exercised without a provider.
const Harness = struct {
    mode: rpc.ChildMode = .echo,
    /// The pid of the last child, so a test can prove it is dead.
    pid: ?i64 = null,

    fn spawn(context: ?*const anyopaque, alloc: std.mem.Allocator, agent_id: []const u8, hash: []const u8) !rpc.ChildProc {
        const raw: *const anyopaque = context.?;
        const self: *@This() = @constCast(@ptrCast(@alignCast(raw)));
        const build_options = @import("build_options");
        const child = try rpc.ChildProc.spawnHarness(alloc, build_options.agent_child_harness_path, self.mode, agent_id, hash);
        if (builtin.os.tag == .windows) {
            // The child tree is owned by a job object there; the run's own
            // cleanup is what the test checks.
            self.pid = null;
        } else {
            self.pid = if (child.proc.id) |id| @intCast(id) else null;
        }
        return child;
    }

    fn spawner(self: *@This()) subagents.Spawner {
        return .{ .context = self, .spawn_fn = spawn };
    }
};

/// A cancel source the test can trip.
const CancelFlag = struct {
    canceled: bool = false,
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },

    const Bind = tools.CancelSrc.Bind(CancelFlag, isCanceled);

    fn isCanceled(self: *CancelFlag) bool {
        return self.canceled;
    }
};

/// Whether the process is still there. A child the run killed and reaped is
/// gone.
fn processAlive(pid: i64) bool {
    if (builtin.os.tag == .windows) {
        return false;
    } else {
        const p: std.posix.pid_t = @intCast(pid);
        std.posix.kill(p, std.posix.SIG.KILL) catch |err| switch (err) {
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
        if (harness.pid) |pid| return pid;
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

    // The description is the package's own text: its execution guidance and
    // its safety guidance.
    try std.testing.expect(std.mem.indexOf(u8, subagents.subagent_description, "Run one child agent on one task.") != null);
    try std.testing.expect(std.mem.indexOf(u8, subagents.subagent_description, "{action:\"list\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, subagents.bg_wait_description, "Wait for background subagent jobs") != null);
    try std.testing.expect(std.mem.indexOf(u8, subagents.bg_wait_description, "{ all: true }") != null);

    // The prompt snippet and the guidelines are the package's too.
    try std.testing.expectEqualStrings("For operator-requested delegation, use subagents; list the agents first and use async:true for independent or long tasks.", subagents.subagent_prompt_snippet);
    try std.testing.expectEqual(@as(usize, 1), subagents.subagent_prompt_guidelines.len);
    try std.testing.expectEqualStrings("Do not invoke subagents unless the operator requested delegation directly or through applicable instructions.", subagents.subagent_prompt_guidelines[0]);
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
    // The package's own headline of a run that started in the background. This
    // run posts no notices, so the receipt says how to collect the result.
    try std.testing.expect(std.mem.indexOf(u8, started.text, "Async: scout [subagent-1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, started.text, "collect it with bg_wait({ id: \"subagent-1\" })") != null);

    // `bg_wait` collects the answer of the job.
    var wait_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"id\":\"subagent-1\",\"timeoutMs\":5000}", .{});
    defer wait_args.deinit();
    var waited = try subagents.executeBgWait(&ctx, wait_args.value);
    defer waited.deinit(alloc);
    try std.testing.expect(!waited.is_err);
    // The package's shape: the wait, the run, and its outcome, then the answer.
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "Waited ") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "for run \"subagent-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "Outcome: 1 complete.") != null);
    try std.testing.expect(std.mem.endsWith(u8, waited.text, "\necho:do it"));

    // A job id this run does not know is an error, not an empty answer.
    var unknown = try std.json.parseFromSlice(std.json.Value, alloc, "{\"id\":\"subagent-99\"}", .{});
    defer unknown.deinit();
    var missing = try subagents.executeBgWait(&ctx, unknown.value);
    defer missing.deinit(alloc);
    try std.testing.expect(missing.is_err);
}

test "P20 a cancelled subagent run stops the child and kills it" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();

    var flag: CancelFlag = .{ .canceled = true };
    const outcome = try run.runForeground(.{ .agent = "scout", .task = "a long task" }, &flag.cancel_src);
    defer alloc.free(outcome.text);
    defer alloc.free(outcome.output);
    try std.testing.expectEqual(subagents.JobState.canceled, outcome.state);

    // The child is dead: the run killed it before it returned. On Windows the
    // job object that owns the child tree is closed with the child.
    if (builtin.os.tag != .windows) {
        const pid = harness.pid orelse return error.TestUnexpectedResult;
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
    const waited = try run.wait(job_id, 100, null);
    try std.testing.expect(waited.timed_out);
    try std.testing.expectEqual(subagents.JobState.running, waited.state);

    // A stop ends the job and kills the child.
    try run.stop(job_id);
    const stopped = try run.wait(job_id, 5000, null);
    try std.testing.expect(!stopped.timed_out);
    try std.testing.expectEqual(subagents.JobState.canceled, stopped.state);
    if (builtin.os.tag != .windows) {
        const pid = waitForPid(&harness, 5000) orelse return error.TestUnexpectedResult;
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
    _ = try run.wait(job_id, 5000, null);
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
            if (harness.pid != null or builtin.os.tag == .windows) return job;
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
    try std.testing.expectError(error.NotBackground, run.wait("subagent-1", 10, null));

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
    const waited = try run.wait("subagent-1", 200, null);
    try std.testing.expect(waited.timed_out);
    try std.testing.expectEqual(subagents.JobState.running, waited.state);

    // A second detach finds nothing to detach, and the stop still works.
    try std.testing.expect(!run.detach("subagent-1"));
    try run.stop("subagent-1");
    const stopped = try run.wait("subagent-1", 10_000, null);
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
    _ = try run.wait(background, 10_000, null);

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
    flag.canceled = true;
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
            var args = std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"agent\":\"scout\",\"task\":\"long\",\"async\":false}", .{}) catch return;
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
    _ = try run.wait("subagent-1", 10_000, null);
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
    var got = try callTool(alloc, &run, "{\"agent\":\"deepseek-worker\",\"task\":\"go\",\"async\":false}");
    defer got.deinit(alloc);
    try std.testing.expect(!got.is_err);
    try std.testing.expectEqualStrings("def|deepseek-worker|acme/m2|high|replace|You are the worker.", got.text);
    try std.testing.expectEqualStrings("You are the worker.", run.jobList()[0].system_prompt.?);

    // A model the call names wins, and then the agent's thinking default
    // does not apply: the model's own suffix decides.
    var named = try callTool(alloc, &run, "{\"agent\":\"deepseek-worker\",\"task\":\"go\",\"model\":\"other/m\",\"async\":false}");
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
    try std.testing.expectEqual(@as(?i64, null), harness.pid);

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

// ---------------------------------------------------------------------------
// Completion notices, `{action:"status"}`, `bg_wait` results, cancel, settle
// ---------------------------------------------------------------------------

const helpers = @import("../test/helpers.zig");

/// A notice sink that keeps every notice it is given. The jobs' worker
/// threads post into it.
const NoticeLog = struct {
    mu: std.Io.Mutex = .init,
    texts: std.ArrayListUnmanaged([]u8) = .empty,
    failure: ?anyerror = null,

    fn sink(self: *NoticeLog) subagents.NoticeSink {
        return .{ .context = self, .post_fn = post, .fail_fn = fail };
    }

    fn post(ctx: ?*anyopaque, text: []const u8) anyerror!void {
        const self: *NoticeLog = @ptrCast(@alignCast(ctx.?));
        const copy = try std.testing.allocator.dupe(u8, text);
        errdefer std.testing.allocator.free(copy);
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        try self.texts.append(std.testing.allocator, copy);
    }

    fn fail(ctx: ?*anyopaque, err: anyerror) void {
        const self: *NoticeLog = @ptrCast(@alignCast(ctx.?));
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.failure == null) self.failure = err;
    }

    fn count(self: *NoticeLog) usize {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.texts.items.len;
    }

    /// How many notices hold this text.
    fn countWith(self: *NoticeLog, needle: []const u8) usize {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var found: usize = 0;
        for (self.texts.items) |text| {
            if (std.mem.indexOf(u8, text, needle) != null) found += 1;
        }
        return found;
    }

    fn deinit(self: *NoticeLog) void {
        for (self.texts.items) |text| std.testing.allocator.free(text);
        self.texts.deinit(std.testing.allocator);
    }
};

/// A cancel source another thread trips: the Esc of a tool call.
const AtomicCancel = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },

    const Bind = tools.CancelSrc.Bind(AtomicCancel, isCanceled);

    fn isCanceled(self: *AtomicCancel) bool {
        return self.flag.load(.acquire);
    }

    fn fireAfter(self: *AtomicCancel, ms: u64) void {
        // A sleep the Io cancels ends early; the flag then fires sooner, which
        // only shortens the wait under test.
        iog.sleepNs(ms * std.time.ns_per_ms) catch |err| switch (err) {
            error.Canceled => {},
        };
        self.flag.store(true, .release);
    }
};

test "P20-NOTIFY the notices of a completed, a failed and a stopped job are the package's shape" {
    const alloc = std.testing.allocator;
    const done = try subagents.noticeText(alloc, .{ .id = "subagent-1", .agent = "scout", .state = .done, .result = "echo:count the files" });
    defer alloc.free(done);
    try helpers.expectSnapText(@src(), "Background task completed: **scout** (subagent-1)\n\necho:count the files\n\nParent action: Read the saved results above and resume the already-authorized parent task, or report completion. If approval is required, explicitly ask the user. Do not silently yield, rerun completed work, or infer new authorization.", done);

    // A failure leads with its first error line, then what the child wrote.
    const failed = try subagents.noticeText(alloc, .{
        .id = "subagent-2",
        .agent = "worker",
        .state = .err,
        .err_msg = "child_timeout: the child agent did not answer in time\nsecond line",
        .output = "  partial work\n",
    });
    defer alloc.free(failed);
    try helpers.expectSnapText(@src(), "Background task failed: **worker** (subagent-2)\n\nError: child_timeout: the child agent did not answer in time\n\npartial work\n\nParent action: Read the saved results above and resume the already-authorized parent task, or report completion. If approval is required, explicitly ask the user. Do not silently yield, rerun completed work, or infer new authorization.", failed);

    // A stopped foreground run the user had detached, which wrote nothing.
    const stopped = try subagents.noticeText(alloc, .{ .id = "subagent-3", .agent = "scout", .state = .canceled, .detached = true });
    defer alloc.free(stopped);
    try helpers.expectSnapText(@src(), "Detached foreground task stopped: **scout** (subagent-3)\n\n(no output)\n\nParent action: Read the saved results above and resume the already-authorized parent task, or report completion. If approval is required, explicitly ask the user. Do not silently yield, rerun completed work, or infer new authorization.", stopped);
}

test "P20-NOTIFY a long result is cut on a UTF-8 boundary and the notice says where the whole text is" {
    const alloc = std.testing.allocator;
    const limit = subagents.preview_max_bytes;
    // ASCII up to one byte before the limit, then a three-byte character the
    // limit would split, then more text.
    const long = try alloc.alloc(u8, limit - 1 + 3 + 10);
    defer alloc.free(long);
    @memset(long, 'x');
    const euro = "\u{20AC}";
    @memcpy(long[limit - 1 ..][0..euro.len], euro);
    try std.testing.expectEqual(limit - 1, subagents.utf8Prefix(long, limit).len);

    const text = try subagents.noticeText(alloc, .{ .id = "subagent-1", .agent = "scout", .state = .done, .result = long });
    defer alloc.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.indexOf(u8, text, euro) == null);
    const note = try std.fmt.allocPrint(alloc, "[Preview: the first {d} of {d} bytes. subagent({{ action: \"status\", id: \"subagent-1\" }}) returns the whole text.]", .{ limit - 1, long.len });
    defer alloc.free(note);
    try std.testing.expect(std.mem.indexOf(u8, text, note) != null);
}

test "P20-NOTIFY each background job notifies once, from its worker, before it ends" {
    const alloc = std.testing.allocator;
    var log: NoticeLog = .{};
    defer log.deinit();

    // A foreground run and three background jobs that answer.
    var echo: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, echo.spawner(), policy_hash);
    defer run.deinit();
    run.setNoticeSink(log.sink());
    try std.testing.expect(run.notifies());
    const foreground = try run.runForeground(.{ .agent = "scout", .task = "foreground" }, null);
    alloc.free(foreground.text);
    alloc.free(foreground.output);
    for ([_][]const u8{ "one", "two", "three" }) |task| _ = try run.spawnBackground(.{ .agent = "scout", .task = task });
    var all = try run.waitAll(alloc, 20_000, null);
    defer all.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), all.finished);
    // A job that ended has queued its notice: the count is exact the moment the
    // wait returns. The foreground run answered its own call and posts none.
    try std.testing.expectEqual(@as(usize, 3), log.count());
    for ([_][]const u8{ "(subagent-2)\n\necho:one", "(subagent-3)\n\necho:two", "(subagent-4)\n\necho:three" }) |needle| {
        try std.testing.expectEqual(@as(usize, 1), log.countWith(needle));
    }
    try std.testing.expectEqual(@as(usize, 0), log.countWith("(subagent-1)"));
    // Waiting again and asking for the status adds none.
    var again = try run.waitAll(alloc, 1000, null);
    again.deinit(alloc);
    const status = try subagents.runStatusText(alloc, &run);
    alloc.free(status);
    try std.testing.expectEqual(@as(usize, 3), log.count());

    // A child that fails, one that times out and one that is stopped notify
    // once each too.
    var broken: Harness = .{ .mode = .exit_on_run };
    var failing = subagents.Run.init(alloc, broken.spawner(), policy_hash);
    defer failing.deinit();
    failing.setNoticeSink(log.sink());
    const failed_id = try failing.spawnBackground(.{ .agent = "worker", .task = "fail" });
    try std.testing.expectEqual(subagents.JobState.err, (try failing.wait(failed_id, 20_000, null)).state);

    var quiet: Harness = .{ .mode = .silent };
    var slow = subagents.Run.init(alloc, quiet.spawner(), policy_hash);
    slow.setNoticeSink(log.sink());
    const timed = try slow.spawnBackground(.{ .agent = "scout", .task = "late", .timeout_ms = 300 });
    const stopped = try slow.spawnBackground(.{ .agent = "scout", .task = "stop me" });
    try slow.stop(stopped);
    try std.testing.expectEqual(subagents.JobState.err, (try slow.wait(timed, 20_000, null)).state);
    try std.testing.expectEqual(subagents.JobState.canceled, (try slow.wait(stopped, 20_000, null)).state);
    // A job the run's end stops posts nothing: its parent is going away.
    _ = try slow.spawnBackground(.{ .agent = "scout", .task = "left running" });
    slow.deinit();

    try std.testing.expectEqual(@as(usize, 6), log.count());
    try std.testing.expectEqual(@as(usize, 1), log.countWith("Background task failed: **worker** (subagent-1)\n\nError: child_exited: "));
    try std.testing.expectEqual(@as(usize, 1), log.countWith("Background task failed: **scout** (subagent-1)\n\nError: child_timeout: the child agent did not answer in time"));
    try std.testing.expectEqual(@as(usize, 1), log.countWith("Background task stopped: **scout** (subagent-2)"));
    try std.testing.expectEqual(@as(usize, 0), log.countWith("stopped: **scout** (subagent-3)"));
    try std.testing.expect(log.failure == null);
}

test "P20-NOTIFY a detached foreground run notifies once it ends" {
    const alloc = std.testing.allocator;
    var log: NoticeLog = .{};
    defer log.deinit();
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    run.setNoticeSink(log.sink());
    var call: ForegroundCall = .{ .run = &run, .args = .{ .agent = "scout", .task = "a long task" } };
    try call.start();
    defer call.join();
    _ = try waitForJob(&run, &harness, "subagent-1", 10_000);
    try std.testing.expect(run.detach("subagent-1"));
    call.join();
    const outcome = call.result orelse return error.TestUnexpectedResult;
    alloc.free(outcome.text);
    alloc.free(outcome.output);
    try run.stop("subagent-1");
    _ = try run.wait("subagent-1", 10_000, null);
    try std.testing.expectEqual(@as(usize, 1), log.count());
    try std.testing.expectEqual(@as(usize, 1), log.countWith("Detached foreground task stopped: **scout** (subagent-1)"));
}

test "P20-STATUS one job by id with its whole result, and every job of the run" {
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});

    var none = try callTool(alloc, &run, "{\"action\":\"status\"}");
    defer none.deinit(alloc);
    try std.testing.expect(!none.is_err);
    try std.testing.expectEqualStrings("No subagent jobs in this session.", none.text);

    // `async` is the default: the call returns the receipt and the job runs.
    var started = try callTool(alloc, &run, "{\"agent\":\"scout\",\"task\":\"look here\\nand there\"}");
    defer started.deinit(alloc);
    try std.testing.expect(!started.is_err);
    try std.testing.expect(std.mem.startsWith(u8, started.text, "Async: scout [subagent-1]\n"));
    try std.testing.expect(std.mem.indexOf(u8, started.text, "subagent({ action: \"status\", id: \"subagent-1\" })") != null);
    _ = try run.wait("subagent-1", 20_000, null);

    var one = try callTool(alloc, &run, "{\"action\":\"status\",\"id\":\"subagent-1\"}");
    defer one.deinit(alloc);
    try std.testing.expect(!one.is_err);
    try std.testing.expect(std.mem.startsWith(u8, one.text, "subagent-1 \u{00B7} scout \u{00B7} background \u{00B7} completed in "));
    try std.testing.expect(std.mem.endsWith(u8, one.text, "\nTask: look here [...]\n\necho:look here\nand there"));

    var listed = try callTool(alloc, &run, "{\"action\":\"status\"}");
    defer listed.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, listed.text, "Subagent jobs of this session (1):\n- subagent-1 \u{00B7} scout \u{00B7} background \u{00B7} completed in "));
    try std.testing.expect(std.mem.endsWith(u8, listed.text, "\nsubagent({ action: \"status\", id: \"...\" }) returns one job's result."));

    // Refusals: an unknown job, an id that is not a string, a field the action
    // does not take, an action pz does not have.
    for ([_][]const u8{
        "{\"action\":\"status\",\"id\":\"subagent-9\"}",
        "{\"action\":\"status\",\"id\":5}",
        "{\"action\":\"status\",\"agent\":\"scout\"}",
        "{\"action\":\"models\"}",
    }) |json| {
        var refused = try callTool(alloc, &run, json);
        defer refused.deinit(alloc);
        try std.testing.expect(refused.is_err);
    }

    // A running job: where its result will go, with and without notices.
    var quiet: Harness = .{ .mode = .silent };
    var slow = subagents.Run.init(alloc, quiet.spawner(), policy_hash);
    defer slow.deinit();
    try dirs.useFor(&slow, &.{"scout"});
    var running = try callTool(alloc, &slow, "{\"agent\":\"scout\",\"task\":\"wait\"}");
    defer running.deinit(alloc);
    var plain = try callTool(alloc, &slow, "{\"action\":\"status\",\"id\":\"subagent-1\"}");
    defer plain.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, " \u{00B7} running for ") != null);
    try std.testing.expect(std.mem.endsWith(u8, plain.text, "It has not ended. bg_wait({ id: \"subagent-1\" }) waits for it."));
    var log: NoticeLog = .{};
    defer log.deinit();
    slow.setNoticeSink(log.sink());
    var notified = try callTool(alloc, &slow, "{\"action\":\"status\",\"id\":\"subagent-1\"}");
    defer notified.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, notified.text, "When it does, its result arrives in this conversation; do not poll for it."));
    slow.setNoticeSink(null);
}

test "P20-WAIT bg_wait returns the results of the jobs it waited for, each cut at the preview limit" {
    const alloc = std.testing.allocator;
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});
    var ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = &run };

    var first = try callTool(alloc, &run, "{\"agent\":\"scout\",\"task\":\"first\"}");
    defer first.deinit(alloc);
    // A task whose echo is longer than the preview limit.
    const big = try alloc.alloc(u8, subagents.preview_max_bytes + 100);
    defer alloc.free(big);
    @memset(big, 'y');
    const big_json = try std.fmt.allocPrint(alloc, "{{\"agent\":\"scout\",\"task\":\"{s}\"}}", .{big});
    defer alloc.free(big_json);
    var second = try callTool(alloc, &run, big_json);
    defer second.deinit(alloc);

    var wait_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"all\":true,\"timeoutMs\":20000}", .{});
    defer wait_args.deinit();
    var waited = try subagents.executeBgWait(&ctx, wait_args.value);
    defer waited.deinit(alloc);
    try std.testing.expect(!waited.is_err);
    try std.testing.expect(std.mem.startsWith(u8, waited.text, "Waited "));
    try std.testing.expect(std.mem.indexOf(u8, waited.text, " for 2 async run(s); done. Outcome: 2 complete.\n\nsubagent-1 \u{00B7} scout \u{00B7} background \u{00B7} completed in ") != null);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "\necho:first\n\nsubagent-2 \u{00B7} scout \u{00B7} background \u{00B7} completed in ") != null);
    const note = try std.fmt.allocPrint(alloc, "[Preview: the first {d} of {d} bytes. subagent({{ action: \"status\", id: \"subagent-2\" }}) returns the whole text.]", .{ subagents.preview_max_bytes, subagents.preview_max_bytes + 100 + "echo:".len });
    defer alloc.free(note);
    try std.testing.expect(std.mem.endsWith(u8, waited.text, note));
    try std.testing.expect(waited.text.len < subagents.preview_max_bytes + 1024);

    // `{action:"status", id}` returns the whole text.
    var whole = try callTool(alloc, &run, "{\"action\":\"status\",\"id\":\"subagent-2\"}");
    defer whole.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, whole.text, big));
}

test "P20-WAIT wait, waitAll and bg_wait end promptly when the call is cancelled" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{ .mode = .silent };
    var run = subagents.Run.init(alloc, harness.spawner(), policy_hash);
    defer run.deinit();
    const id = try run.spawnBackground(.{ .agent = "scout", .task = "a long task" });

    // The wait would take thirty minutes; a cancel from another thread ends it.
    var cancel: AtomicCancel = .{};
    const tripper = try std.Thread.spawn(.{}, AtomicCancel.fireAfter, .{ &cancel, @as(u64, 50) });
    const before = iog.unixMilli();
    const waited = try run.wait(id, subagents.max_wait_timeout_ms, &cancel.cancel_src);
    tripper.join();
    try std.testing.expect(waited.canceled);
    try std.testing.expect(!waited.timed_out);
    try std.testing.expectEqual(subagents.JobState.running, waited.state);
    try std.testing.expect(iog.unixMilli() - before < 10_000);

    var all_cancel: AtomicCancel = .{};
    const all_tripper = try std.Thread.spawn(.{}, AtomicCancel.fireAfter, .{ &all_cancel, @as(u64, 50) });
    const all_before = iog.unixMilli();
    var all = try run.waitAll(alloc, subagents.max_wait_timeout_ms, &all_cancel.cancel_src);
    defer all.deinit(alloc);
    all_tripper.join();
    try std.testing.expect(all.canceled);
    try std.testing.expect(!all.timed_out);
    try std.testing.expectEqual(@as(usize, 0), all.finished);
    try std.testing.expect(iog.unixMilli() - all_before < 10_000);

    // The tool: a cancelled call answers at once, and the job keeps running.
    var tripped: AtomicCancel = .{};
    tripped.flag.store(true, .release);
    var ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = &run, .cancel = &tripped.cancel_src };
    for ([_][]const u8{ "{\"id\":\"subagent-1\"}", "{\"all\":true}" }) |json| {
        var args = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer args.deinit();
        var answer = try subagents.executeBgWait(&ctx, args.value);
        defer answer.deinit(alloc);
        try std.testing.expect(answer.is_err);
        try std.testing.expect(std.mem.startsWith(u8, answer.text, "bg_wait: the wait was cancelled; "));
    }
    try std.testing.expectEqual(subagents.JobState.running, run.findJob(id).?.getState());
}

test "P20-SETTLE settle waits for every running background job and stops on cancel" {
    const alloc = std.testing.allocator;
    var log: NoticeLog = .{};
    defer log.deinit();
    var echo: Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, echo.spawner(), policy_hash);
    defer run.deinit();
    run.setNoticeSink(log.sink());
    // Nothing running: settled at once.
    try std.testing.expectEqual(subagents.Settled.settled, try run.settle(null));
    _ = try run.spawnBackground(.{ .agent = "scout", .task = "one" });
    _ = try run.spawnBackground(.{ .agent = "scout", .task = "two" });
    try std.testing.expectEqual(subagents.Settled.settled, try run.settle(null));
    // Every job ended, and so every notice is queued.
    for (run.jobList()) |job| try std.testing.expect(job.getState().terminal());
    try std.testing.expectEqual(@as(usize, 2), log.count());

    // A job that does not end: the run's cancel stops the wait.
    var quiet: Harness = .{ .mode = .silent };
    var slow = subagents.Run.init(alloc, quiet.spawner(), policy_hash);
    defer slow.deinit();
    _ = try slow.spawnBackground(.{ .agent = "scout", .task = "wait" });
    var cancel: AtomicCancel = .{};
    const tripper = try std.Thread.spawn(.{}, AtomicCancel.fireAfter, .{ &cancel, @as(u64, 50) });
    const before = iog.unixMilli();
    const settled = try slow.settle(&cancel.cancel_src);
    tripper.join();
    try std.testing.expectEqual(subagents.Settled.canceled, settled);
    try std.testing.expect(iog.unixMilli() - before < 10_000);
}
