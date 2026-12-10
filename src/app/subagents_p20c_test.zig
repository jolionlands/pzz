//! Row P20, part C (`P20-C`): the tests of the `pi-subagents` 0.73.1
//! package's remaining non-interactive commands.
//!
//! Every test writes its own session, artifacts, profile and settings under a
//! temp directory and reads the package's temp root from the context's
//! environment overlay, so no real `~/.pi` or `~/.pz` directory is touched and
//! no model is called.
const std = @import("std");
const oh = @import("ohsnap"){};
const iog = @import("iog");
const cmds = @import("subagents_cmds.zig");
const cost = @import("subagent_cost.zig");
const subagents = @import("../core/subagents.zig");
const plugin = @import("../core/tools/plugin.zig");

const Fixture = cmds.Fixture;

/// The rule between the report's children and its totals
/// (`subagent-cost.js:304`).
const rule = "────────────────────────────";

/// A context over the fixture with a session `s1` in `<root>/sessions` and the
/// package's temp root under `<root>/temp`.
fn costCtx(fixture: *Fixture) !cmds.Ctx {
    const a = fixture.alloc();
    var ctx = fixture.ctx();
    ctx.session_dir = try std.fs.path.join(a, &.{ fixture.root, "sessions" });
    ctx.session_id = "s1";
    const temp = try std.fs.path.join(a, &.{ fixture.root, "temp" });
    const overlay = try a.alloc(cmds.paths.EnvVar, 1);
    overlay[0] = .{ .name = "PI_SUBAGENTS_TEMP_ROOT", .value = temp };
    ctx.env = .{ .overlay = overlay };
    return ctx;
}

const session_header =
    \\{"type":"session","version":3,"id":"s1","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/x"}
    \\
;

test "P20-C /subagent-cost collects the parent, the children and the async artifacts from the session" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var ctx = try costCtx(&fixture);
    // The session: a user turn, two assistant turns, a compaction, a foreground
    // `subagent` result, an async launch, and one entry on a branch the leaf
    // does not reach (its usage must not count).
    try fixture.write("sessions/s1.jsonl", session_header ++
        \\{"type":"message","id":"a1","parentId":null,"message":{"role":"user","content":"hi"}}
        \\{"type":"message","id":"a2","parentId":"a1","message":{"role":"assistant","content":[],"usage":{"input":1200,"output":300,"cacheRead":2000,"cacheWrite":0,"cost":{"total":0.0123}}}}
        \\{"type":"message","id":"b1","parentId":"a1","message":{"role":"assistant","content":[],"usage":{"input":9999,"output":9999,"cost":{"total":9}}}}
        \\{"type":"message","id":"a3","parentId":"a2","message":{"role":"toolResult","toolName":"subagent","details":{"mode":"single","results":[{"agent":"worker","runId":"run-1","usage":{"input":500,"output":100,"cacheRead":0,"cacheWrite":0,"cost":0.5,"turns":3},"sessionFile":"/s/w.jsonl"}]}}}
        \\{"type":"message","id":"a4","parentId":"a3","message":{"role":"assistant","content":[],"usage":{"input":800,"output":200,"cost":{"total":0.0077}}}}
        \\{"type":"compaction","id":"a5","parentId":"a4","summary":"s","usage":{"input":100,"output":50,"cost":{"total":0.001}}}
        \\{"type":"message","id":"a6","parentId":"a5","message":{"role":"toolResult","toolName":"subagent","details":{"mode":"single","asyncId":"async-1","results":[]}}}
        \\
    );
    // The async run has two steps, so the artifacts are suffixed with the flat
    // step index; only the first step's metadata is there.
    const status = try std.fmt.allocPrint(a, "{{\"cwd\":\"{s}\",\"steps\":[{{\"agent\":\"scout\",\"status\":\"complete\"}},{{\"agent\":\"critic\",\"status\":\"complete\"}}]}}", .{"/x"});
    try fixture.write("temp/async-subagent-runs/async-1/status.json", status);
    try fixture.write("sessions/subagent-artifacts/async-1_scout_0_meta.json",
        \\{"runId":"async-1","agent":"scout","usage":{"input":40,"output":10,"cost":0.002,"turns":1}}
    );
    const reply = try cmds.execute(ctx, .subagent_cost, "");
    try cmds.expectReply(reply, "Subagent cost\n\n" ++
        "Parent: \u{2191}2.1k \u{2193}550 $0.0210 (cache read 2.0k, 2 turns)\n" ++
        "Child 1 (worker): \u{2191}500 \u{2193}100 $0.5000 (3 turns)\n" ++
        "  Session: /s/w.jsonl\n" ++
        "Child 2 (scout): \u{2191}40 \u{2193}10 $0.0020 (1 turn)\n" ++
        "Async child usage unavailable: 1.\n" ++
        rule ++ "\n" ++
        "Children: \u{2191}540 \u{2193}110 $0.5020 (4 turns)\n" ++
        "Total: \u{2191}2.6k \u{2193}660 $0.5230 (cache read 2.0k, 6 turns)");
    // A run with no session file has nothing to collect.
    ctx.session_id = null;
    const empty = try cmds.execute(ctx, .subagent_cost, "");
    try cmds.expectReply(empty, "Subagent cost\n\nParent: \u{2191}0 \u{2193}0 $0.0000\nNo subagent child usage found in this session.\n" ++ rule ++ "\nChildren: \u{2191}0 \u{2193}0 $0.0000\nTotal: \u{2191}0 \u{2193}0 $0.0000");
}

test "P20-C /subagent-cost reads workflow receipts, bg_wait completions and slash results once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ctx = try costCtx(&fixture);
    // A workflow launch, a `bg_wait` completion of an async run whose results
    // carry usage already (so the run's status files are not read for it), and
    // a slash result that carries one child.
    try fixture.write("sessions/s1.jsonl", session_header ++
        \\{"type":"message","id":"a1","parentId":null,"message":{"role":"toolResult","toolName":"subagent","details":{"mode":"workflow","runId":"wf-1","results":[]}}}
        \\{"type":"message","id":"a2","parentId":"a1","message":{"role":"toolResult","toolName":"bg_wait","details":{"mode":"management","results":[],"completions":[{"runId":"async-9","mode":"single","results":[{"agent":"oracle","runId":"async-9","usage":{"input":10,"output":5,"cost":0.01,"turns":1}}]}]}}}
        \\{"type":"message","id":"a3","parentId":"a2","message":{"role":"toolResult","toolName":"subagent","details":{"mode":"single","asyncId":"async-9","results":[]}}}
        \\{"type":"custom_message","id":"a4","parentId":"a3","customType":"subagent-slash-result","content":"x","display":true,"details":{"requestId":"r1","result":{"content":[{"type":"text","text":"ok"}],"details":{"mode":"single","results":[{"agent":"oracle","runId":"async-9","usage":{"input":10,"output":5,"cost":0.01,"turns":1}},{"agent":"scout","usage":{"input":7,"output":3,"cost":0,"turns":2},"sessionFile":"/s/scout.jsonl"}]}}}}
        \\
    );
    try fixture.write("temp/async-subagent-runs/wf-1/status.json", "{\"cwd\":\"/x\",\"steps\":[]}");
    try fixture.write("temp/async-subagent-runs/wf-1/workflow-receipt.json",
        \\{"version":1,"workflowRunId":"wf-1","state":"complete","createdAt":1,"entries":{"build":{"key":"build","agent":"worker","continuation":{"runIds":["wf-r1"]},"latestRunId":"wf-r1"},"check":{"key":"check","latestRunId":"wf-r2"}},"workflowChildren":{"version":1,"parentToolCallId":"t","workflowRunId":"wf-1","inventoryComplete":true,"workflowState":"completed","children":[{"childId":"check","runId":"wf-r2","agent":"reviewer","state":"completed"},{"childId":"extra","runId":"wf-r3","agent":"scout","state":"completed"},{"childId":"lost","runId":"wf-r4","state":"completed"}]}}
    );
    try fixture.write("sessions/subagent-artifacts/wf-r1_worker_meta.json",
        \\{"runId":"wf-r1","agent":"worker","usage":{"input":100,"output":50,"cacheRead":10,"cost":{"total":0.25},"turns":2}}
    );
    // `wf-r2`'s metadata names another run, so it does not count.
    try fixture.write("sessions/subagent-artifacts/wf-r2_reviewer_meta.json",
        \\{"runId":"someone-else","agent":"reviewer","usage":{"input":1,"output":1,"cost":1,"turns":1}}
    );
    try fixture.write("sessions/subagent-artifacts/wf-r3_scout_0_meta.json",
        \\{"runId":"wf-r3","agent":"scout","usage":{"input":3,"output":2,"cost":0.003,"turns":1}}
    );
    const reply = try cmds.execute(ctx, .subagent_cost, "");
    // oracle (once: the slash result repeats the completion's run id), worker,
    // scout (from the slash result, then the receipt's `wf-r3` row is another
    // run), and two unresolved: `wf-r2` (no valid metadata) and `wf-r4` (no
    // agent).
    try cmds.expectReply(reply, "Subagent cost\n\n" ++
        "Parent: \u{2191}0 \u{2193}0 $0.0000\n" ++
        "Child 1 (oracle): \u{2191}10 \u{2193}5 $0.0100 (1 turn)\n" ++
        "Child 2 (scout): \u{2191}7 \u{2193}3 $0.0000 (2 turns)\n" ++
        "  Session: /s/scout.jsonl\n" ++
        "Child 3 (worker): \u{2191}100 \u{2193}50 $0.2500 (cache read 10, 2 turns)\n" ++
        "Child 4 (scout): \u{2191}3 \u{2193}2 $0.0030 (1 turn)\n" ++
        "Async child usage unavailable: 2.\n" ++
        rule ++ "\n" ++
        "Children: \u{2191}120 \u{2193}60 $0.2630 (cache read 10, 6 turns)\n" ++
        "Total: \u{2191}120 \u{2193}60 $0.2630 (cache read 10, 6 turns)");
}

test "P20-C cost: a run's own children report their usage in the package's lines and totals" {
    // `collectSubagentCost` reads a child's usage from the session's
    // `subagent` tool-result details (`subagent-cost.js:169-172`, `addChild`);
    // pz's children run with `--no-session` (`child.zig:472`), so the run hands
    // the command its jobs instead and each job is one child with the
    // package's identity `run:<id>` (`subagent-cost.js:145`).
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    // The child reports two usage frames over the RPC: 12 in, 5 out, 3 cache
    // read, 1 cache write, $0.0020 (`ChildMode.usage`).
    var harness: cmds.Harness = .{ .mode = .usage };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    try fixture.workerAgent();
    try fixture.scoutAgent();
    run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    var tool_ctx: plugin.Ctx = .{ .alloc = a, .subagents = &run };
    var args = try std.json.parseFromSlice(std.json.Value, a, "{\"agent\":\"worker\",\"task\":\"work\",\"async\":false}", .{});
    defer args.deinit();
    var launched = try subagents.executeSubagent(&tool_ctx, args.value);
    defer launched.deinit(a);
    try std.testing.expect(!launched.is_err);
    try std.testing.expectEqual(@as(usize, 1), run.jobList().len);

    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .subagent_cost, "");
    // `formatSubagentCostReport` (`subagent-cost.js:290-306`): the parent under
    // the heading, one `formatCostUsage` line per child, the rule, then the
    // children's total and the total.
    const want = try std.fmt.allocPrint(a,
        \\Subagent cost
        \\
        \\Parent: ↑0 ↓0 $0.0000
        \\Child 1 (worker): ↑12 ↓5 $0.0020 (cache read 3, cache write 1, 2 turns)
        \\{s}
        \\Children: ↑12 ↓5 $0.0020 (cache read 3, cache write 1, 2 turns)
        \\Total: ↑12 ↓5 $0.0020 (cache read 3, cache write 1, 2 turns)
    , .{rule});
    try cmds.expectReply(reply, want);
}

test "P20-C cost: a job that reported no usage leaves the package's empty report" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    try fixture.workerAgent();
    try fixture.scoutAgent();
    run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    var tool_ctx: plugin.Ctx = .{ .alloc = a, .subagents = &run };
    var args = try std.json.parseFromSlice(std.json.Value, a, "{\"agent\":\"worker\",\"task\":\"work\",\"async\":false}", .{});
    defer args.deinit();
    var launched = try subagents.executeSubagent(&tool_ctx, args.value);
    defer launched.deinit(a);
    try std.testing.expect(!launched.is_err);

    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .subagent_cost, "");
    // `usageHasValue` refuses a child without a number, so `addChild` drops it
    // and the report says so (`subagent-cost.js:26`, `:294-295`).
    try cmds.expectReply(reply, "Subagent cost\n\nParent: \u{2191}0 \u{2193}0 $0.0000\n" ++
        "No subagent child usage found in this session.\n" ++ rule ++ "\n" ++
        "Children: \u{2191}0 \u{2193}0 $0.0000\nTotal: \u{2191}0 \u{2193}0 $0.0000");
}

test "P20-C cost: two jobs are numbered in the order they completed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var harness: cmds.Harness = .{ .mode = .usage };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    try fixture.workerAgent();
    try fixture.scoutAgent();
    run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    var tool_ctx: plugin.Ctx = .{ .alloc = a, .subagents = &run };
    const tasks = [_][]const u8{
        "{\"agent\":\"worker\",\"task\":\"first\",\"async\":false}",
        "{\"agent\":\"scout\",\"task\":\"second\",\"async\":false}",
    };
    for (tasks) |task| {
        var args = try std.json.parseFromSlice(std.json.Value, a, task, .{});
        defer args.deinit();
        var launched = try subagents.executeSubagent(&tool_ctx, args.value);
        defer launched.deinit(a);
        try std.testing.expect(!launched.is_err);
    }
    try std.testing.expectEqual(@as(usize, 2), run.jobList().len);
    // The package numbers the children in the order the session records them,
    // which is the order they completed in; a job's `ended_ms` is that order.
    try std.testing.expect(run.jobList()[0].ended_ms.? <= run.jobList()[1].ended_ms.?);

    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .subagent_cost, "");
    try expectContains(reply.text, "\nChild 1 (worker): \u{2191}12 \u{2193}5 $0.0020 (cache read 3, cache write 1, 2 turns)\n");
    try expectContains(reply.text, "\nChild 2 (scout): \u{2191}12 \u{2193}5 $0.0020 (cache read 3, cache write 1, 2 turns)\n");
    try expectContains(reply.text, "\nChildren: \u{2191}24 \u{2193}10 $0.0040 (cache read 6, cache write 2, 4 turns)\n");
    try expectContains(reply.text, "\nTotal: \u{2191}24 \u{2193}10 $0.0040 (cache read 6, cache write 2, 4 turns)");
}

test "P20-C the usage a record states is read the way the package reads it" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const parse = struct {
        fn run(al: std.mem.Allocator, text: []const u8) !std.json.Value {
            return (try std.json.parseFromSlice(std.json.Value, al, text, .{})).value;
        }
    }.run;
    // A cost that is a number, a missing field, a negative number and a string.
    const plain = cost.usageFromValue(try parse(alloc, "{\"input\":12,\"output\":-3,\"cacheRead\":\"x\",\"cost\":0.5}"), null).?;
    try std.testing.expectEqual(@as(f64, 12), plain.input);
    try std.testing.expectEqual(@as(f64, 0), plain.output);
    try std.testing.expectEqual(@as(f64, 0), plain.cache_read);
    try std.testing.expectEqual(@as(f64, 0.5), plain.cost);
    // The turns come from the override when there is one, else from the record.
    try std.testing.expectEqual(@as(f64, 1), cost.usageFromValue(try parse(alloc, "{\"turns\":7}"), 1).?.turns);
    try std.testing.expectEqual(@as(f64, 7), cost.usageFromValue(try parse(alloc, "{\"turns\":7}"), null).?.turns);
    // A record whose turns are not a safe integer is no usage.
    try std.testing.expect(cost.usageFromValue(try parse(alloc, "{\"turns\":1.5}"), null) == null);
    // A value that is no record (an array, a number) is no usage.
    try std.testing.expect(cost.usageFromValue(try parse(alloc, "[1]"), null) == null);
    try std.testing.expect(cost.usageFromValue(try parse(alloc, "3"), null) == null);
    // The token text: `1.5M` and `2M`, never `2.0M`.
    try std.testing.expectEqualStrings("2M", try cost.formatTokens(alloc, 2_000_000));
    try std.testing.expectEqualStrings("1.5M", try cost.formatTokens(alloc, 1_540_000));
}

// ---------------------------------------------------------------------------
// /subagents-doctor (`doctor.js:246-292`)
// ---------------------------------------------------------------------------

test "P20-C /subagents-doctor prints the package's sections from the run's own facts" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try fixture.workerAgent();
    try fixture.write("agent/skills/review/SKILL.md", "---\nname: review\ndescription: Reviews\n---\nbody\n");
    try fixture.write("agent/extensions/subagent/config.json",
        \\{"maxSubagentSpawnsPerSession":5,"maxActiveAsyncRunsPerSession":2,"intercomBridge":{"mode":"fork-only"}}
    );
    try fixture.write("sessions/s1.jsonl", session_header);
    // The temp root: the async directory is there, the results directory is
    // not, and the chain-runs path is a file.
    try fixture.write("temp/async-subagent-runs/.keep", "");
    try fixture.write("temp/chain-runs", "not a directory");
    var ctx = try costCtx(&fixture);
    const temp = try std.fs.path.join(a, &.{ fixture.root, "temp" });
    const overlay = try a.alloc(cmds.paths.EnvVar, 4);
    overlay[0] = .{ .name = "PI_SUBAGENTS_TEMP_ROOT", .value = temp };
    overlay[1] = .{ .name = "PI_SUBAGENT_MAX_SPAWNS_PER_RUN", .value = "7" };
    overlay[2] = .{ .name = "PI_SUBAGENT_PARENT_SESSION", .value = "  parent-1  " };
    overlay[3] = .{ .name = "PI_SUBAGENT_CHILD", .value = null };
    ctx.env = .{ .overlay = overlay };
    const reply = try cmds.execute(ctx, .subagents_doctor, "");
    const async_dir = try std.fs.path.join(a, &.{ temp, "async-subagent-runs" });
    const results_dir = try std.fs.path.join(a, &.{ temp, "async-subagent-results" });
    const chain_dir = try std.fs.path.join(a, &.{ temp, "chain-runs" });
    const session_file = try std.fs.path.join(a, &.{ fixture.root, "sessions", "s1.jsonl" });
    const session_dir = try std.fs.path.join(a, &.{ fixture.root, "sessions" });
    const want = try std.fmt.allocPrint(a,
        \\Subagents doctor report
        \\
        \\Runtime
        \\- cwd: {s}
        \\- async support: unavailable
        \\- configured session dir: not configured
        \\- current session file: {s}
        \\- current session dir: {s}
        \\- current session id: s1
        \\
        \\Filesystem
        \\- temp root: ok ({s})
        \\- async runs: ok ({s})
        \\- results: missing ({s})
        \\- chain runs: failed ({s}) — Error: not a directory: {s}
        \\
        \\Discovery
        \\- agents: total 1 (builtin 0, package 0, user 1, project 0)
        \\- skills: total 1 (user 1)
        \\
        \\Spawn budget
        \\- usage: 0/5 used, 5 remaining (configured 5; granted 0; grant allowance 5)
        \\- recent grants: none
        \\- reset boundary: a new parent session resets usage and grants; compaction does not
        \\
        \\Run fan-out budget
        \\- configured limit: 7 (environment)
        \\- usage: available after a run starts
        \\- reset boundary: cumulative claims are never released; a new top-level run creates a new budget
        \\
        \\Active async capacity
        \\- usage: 0/2 used
        \\- scope: top-level async runs in the current parent session; foreground and nested workflow children are not charged again
        \\- release: terminal state plus matching observed process-terminal proof, or abandoned-timeout for failed runs with a dead runner PID and stale activity when enabled; false keeps unknown-proof slots
        \\
        \\Workflow script
        \\- helpers: unavailable (pz's native subagent tool runs one child agent and refuses workflowScript)
        \\
        \\Permission system
        \\- root parent session: ignored legacy process-global value — root sessions do not use it for routing
        \\- foreground external ask forwarding: unavailable until the permission extension supports a session-scoped target
        \\- subagent process: no
        \\
        \\Intercom bridge
        \\- bridge: inactive (bridge mode is fork-only and context is not fork)
        \\- mode: fork-only; context: unspecified
        \\- orchestrator target: subagent-chat-s1
        \\- supervisor channel: unavailable (native:pi-subagents-supervisor-channel)
    , .{ fixture.cwd, session_file, session_dir, temp, async_dir, results_dir, chain_dir, chain_dir });
    try cmds.expectReply(reply, want);
}

test "P20-C /subagents-doctor reads the defaults, the child flag and a configured session directory" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var ctx = fixture.ctx();
    const temp = try std.fs.path.join(a, &.{ fixture.root, "temp" });
    const overlay = try a.alloc(cmds.paths.EnvVar, 4);
    overlay[0] = .{ .name = "PI_SUBAGENTS_TEMP_ROOT", .value = temp };
    overlay[1] = .{ .name = "PI_SUBAGENT_CHILD", .value = "1" };
    overlay[2] = .{ .name = "PI_SUBAGENT_PARENT_SESSION", .value = "parent-1" };
    overlay[3] = .{ .name = "PI_SUBAGENT_MAX_SPAWNS_PER_SESSION", .value = "0" };
    ctx.env = .{ .overlay = overlay };
    try fixture.write("agent/extensions/subagent/config.json", "{\"defaultSessionDir\":\"/var/pi-sessions\",\"maxSubagentSpawnsPerSession\":9}");
    const reply = try cmds.execute(ctx, .subagents_doctor, "");
    const text = reply.text;
    // An environment limit of 0 means no limit, whatever the config says.
    try std.testing.expect(std.mem.indexOf(u8, text, "\n\nSpawn budget\n- usage: unlimited\n- recent grants: none\n") != null);
    // The default is 64, from neither the environment nor the config.
    try std.testing.expect(std.mem.indexOf(u8, text, "\n- configured limit: 64 (default)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\n- usage: 0/unlimited used\n") != null);
    // A child process with a parent session names it as its forwarding target.
    try std.testing.expect(std.mem.indexOf(u8, text, "\n- runner parent session: set (parent-1) — explicit target for this dedicated child process\n- subagent process: yes (PI_SUBAGENT_CHILD=1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "foreground external ask forwarding") == null);
    // The configured directory is resolved; there is no session in this run.
    if (@import("builtin").os.tag != .windows) {
        try std.testing.expect(std.mem.indexOf(u8, text, "\n- configured session dir: /var/pi-sessions\n- current session file: not available\n- current session dir: not available\n- current session id: not available\n") != null);
    }
    // No orchestrator target without a session: the bridge says so.
    try std.testing.expect(std.mem.indexOf(u8, text, "\n- bridge: inactive (orchestrator target is not available)\n- mode: always; context: unspecified\n- orchestrator target: not available\n") != null);
}

test "P20-C the session's spawn limit and async capacity refuse a launch with the package's text" {
    const alloc = std.testing.allocator;
    var fixture = try cmds.Fixture.init();
    defer fixture.deinit();
    try fixture.scoutAgent();
    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(alloc, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    run.max_spawns = 2;
    var ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = &run };
    var one = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"a\",\"async\":false}", .{});
    defer one.deinit();
    var first = try subagents.executeSubagent(&ctx, one.value);
    defer first.deinit(alloc);
    try std.testing.expect(!first.is_err);
    try std.testing.expectEqual(@as(u64, 1), run.spawnCount());
    var second = try subagents.executeSubagent(&ctx, one.value);
    defer second.deinit(alloc);
    try std.testing.expect(!second.is_err);
    // The third launch is past the limit: the package's text, and nothing starts.
    var third = try subagents.executeSubagent(&ctx, one.value);
    defer third.deinit(alloc);
    try std.testing.expect(third.is_err);
    try std.testing.expectEqualStrings("Subagent spawn limit reached for this session (2/2 used, 1 requested). 0 remaining; the declared run cannot fit, so no children were started. Grant budget explicitly from the root interactive session or start a new session.", third.text);
    try std.testing.expectEqual(@as(u64, 2), run.spawnCount());
    try std.testing.expectEqual(@as(usize, 2), run.jobList().len);

    // Active async capacity: one background child at a time.
    var quiet: cmds.Harness = .{ .mode = .silent };
    var busy = subagents.Run.init(alloc, quiet.spawner(), cmds.test_policy_hash);
    defer busy.deinit();
    busy.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    busy.max_active_async = 1;
    var busy_ctx: plugin.Ctx = .{ .alloc = alloc, .subagents = &busy };
    var bg = try std.json.parseFromSlice(std.json.Value, alloc, "{\"agent\":\"scout\",\"task\":\"a\",\"async\":true}", .{});
    defer bg.deinit();
    var started = try subagents.executeSubagent(&busy_ctx, bg.value);
    defer started.deinit(alloc);
    try std.testing.expect(!started.is_err);
    try std.testing.expectEqual(@as(u64, 1), busy.activeAsync());
    var refused = try subagents.executeSubagent(&busy_ctx, bg.value);
    defer refused.deinit(alloc);
    try std.testing.expect(refused.is_err);
    try std.testing.expectEqualStrings("Active async run capacity exhausted: 1/1 used.", refused.text);
    try std.testing.expectEqual(@as(u64, 1), busy.spawnCount());
}

// ---------------------------------------------------------------------------
// The provider catalog, the generated profiles and the probe
// ---------------------------------------------------------------------------

const prof = cmds.prof;
const stub_fixture = @import("../test/stub_fixture.zig");
const build_options = @import("build_options");
const pi_format = @import("../core/session/pi_format.zig");

/// The first probe the package sends for `fullId`, as the stub records it
/// (`-p --model <id> --no-tools 'Reply with exactly "OK".'`, `profiles.js:225`).
fn expectProbes(fixture: *Fixture, ids: []const []const u8) !void {
    const a = fixture.alloc();
    var want: std.ArrayListUnmanaged(u8) = .empty;
    for (ids) |id| try want.print(a, "-p\x00--model\x00{s}\x00--no-tools\x00Reply with exactly \"OK\".\x00", .{id});
    try std.testing.expectEqualStrings(want.items, try probeLog(fixture));
}

/// Installs a stub `pi` in `<root>/bin` that answers every probe the way
/// `spec` says, and returns the probe spec that runs it. The stub records the
/// arguments it was given in `<root>/bin/pi.log`.
fn installProbe(fixture: *Fixture, spec: stub_fixture.Spec) !prof.ProbeSpec {
    const a = fixture.alloc();
    const bin = try std.fs.path.join(a, &.{ fixture.root, "bin" });
    try iog.makePath(fixture.tmp.dir, "bin");
    const log = try std.fs.path.join(a, &.{ bin, "pi.log" });
    const stub_exe = try iog.realpathAlloc(a, iog.cwd(), build_options.stub_cli_path);
    try stub_fixture.install(a, fixture.tmp.dir, "bin", bin, "pi", stub_exe, log, spec);
    const name = try stub_fixture.stubFileName(a, "pi");
    return .{ .exe = try std.fs.path.join(a, &.{ bin, name }), .timeout_ms = 20_000 };
}

fn probeLog(fixture: *Fixture) ![]u8 {
    return fixture.read("bin/pi.log") catch return fixture.alloc().dupe(u8, "");
}

const acme_registry = [_]prof.RegistryModel{
    .{ .provider = "acme", .id = "m1", .name = "Acme Flash", .reasoning = false, .context_window = 100_000, .max_tokens = 4_000, .cost = .{ .input = 0.1, .output = 0.4 } },
    .{ .provider = "acme", .id = "m2", .reasoning = true, .context_window = 200_000, .max_tokens = 8_000, .cost = .{ .input = 1, .output = 3 } },
    .{ .provider = "other", .id = "x" },
};

fn parseFile(fixture: *Fixture, relative: []const u8) !std.json.Value {
    const bytes = try fixture.read(relative);
    return (try std.json.parseFromSlice(std.json.Value, fixture.alloc(), bytes, .{})).value;
}

test "P20-C /subagents-refresh-provider-models builds the catalog, probes every model and reuses a fresh one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var ctx = fixture.ctx();
    ctx.registry = &acme_registry;
    ctx.probe = try installProbe(&fixture, .{ .stdout = "OK\n" });
    const catalog_path = try std.fs.path.join(a, &.{ fixture.agent_dir, "profiles", "pi-subagents", "providers", "acme.models.json" });

    const first = try cmds.execute(ctx, .subagents_refresh_provider_models, "acme");
    try std.testing.expect(!first.is_error);
    const catalog = try parseFile(&fixture, "agent/profiles/pi-subagents/providers/acme.models.json");
    const refreshed_at = catalog.object.get("refreshedAt").?.string;
    const want = try std.fmt.allocPrint(a, "Provider model catalog\nProvider: acme\nStatus: refreshed\nFile: {s}\nModels: 2\nRefreshed at: {s}", .{ catalog_path, refreshed_at });
    // Both models state a price, a window and a cap, so neither falls back to
    // its name and the package's heuristic warning is not printed.
    try expectText(first, want);

    // The catalog: the provider's two models in rank order, each probed.
    try std.testing.expectEqualStrings("acme", catalog.object.get("provider").?.string);
    try std.testing.expectEqual(@as(i64, 7), catalog.object.get("maxAgeDays").?.integer);
    const sources = catalog.object.get("sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), sources.len);
    try std.testing.expectEqualStrings("runtime-registry", sources[0].string);
    try std.testing.expectEqualStrings("live-probe", sources[1].string);
    try std.testing.expectEqualStrings("heuristic-classifier", sources[2].string);
    const models = catalog.object.get("models").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("acme/m1", models[0].object.get("fullId").?.string);
    try std.testing.expectEqualStrings("acme/m2", models[1].object.get("fullId").?.string);
    const m1 = models[0].object;
    const observed = m1.get("observed").?.object;
    try std.testing.expect(observed.get("availableInRegistry").?.bool);
    try std.testing.expectEqualStrings("Acme Flash", observed.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), observed.get("thinkingLevels").?.array.items.len);
    try std.testing.expectEqualStrings("ok", observed.get("probe").?.object.get("status").?.string);
    try std.testing.expectEqualStrings("OK", observed.get("probe").?.object.get("message").?.string);
    const derived = m1.get("derived").?.object;
    try std.testing.expectEqual(@as(i64, -100), derived.get("profileRank").?.integer);
    try std.testing.expectEqualStrings("cheap", derived.get("costTier").?.string);
    try std.testing.expectEqualStrings("weak", derived.get("qualityTier").?.string);
    try std.testing.expectEqual(@as(i64, 925), models[1].object.get("derived").?.object.get("profileRank").?.integer);
    try std.testing.expectEqual(@as(usize, 6), models[1].object.get("observed").?.object.get("thinkingLevels").?.array.items.len);
    // `JSON.stringify(value, null, 2)` and a newline.
    const raw = try fixture.read("agent/profiles/pi-subagents/providers/acme.models.json");
    try std.testing.expect(std.mem.startsWith(u8, raw, "{\n  \"provider\": \"acme\",\n  \"refreshedAt\": \""));
    try std.testing.expect(std.mem.endsWith(u8, raw, "}\n"));
    // One probe per model, with the package's arguments.
    try expectProbes(&fixture, &.{ "acme/m1", "acme/m2" });

    // A fresh catalog is reused: no probe runs.
    const again = try cmds.execute(ctx, .subagents_refresh_provider_models, "acme");
    try std.testing.expect(std.mem.indexOf(u8, again.text, "\nStatus: fresh cache reused\n") != null);
    try expectProbes(&fixture, &.{ "acme/m1", "acme/m2" });
    // `--force` rebuilds it.
    const forced = try cmds.execute(ctx, .subagents_refresh_provider_models, "acme --force");
    try std.testing.expect(std.mem.indexOf(u8, forced.text, "\nStatus: refreshed\n") != null);
    try expectProbes(&fixture, &.{ "acme/m1", "acme/m2", "acme/m1", "acme/m2" });
    // A catalog older than seven days is rebuilt.
    try fixture.write("agent/profiles/pi-subagents/providers/acme.models.json", "{\"provider\":\"acme\",\"refreshedAt\":\"2020-01-01T00:00:00.000Z\",\"models\":[]}");
    const stale = try cmds.execute(ctx, .subagents_refresh_provider_models, "acme");
    try std.testing.expect(std.mem.indexOf(u8, stale.text, "\nStatus: refreshed\nFile: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, stale.text, "\nModels: 2\n") != null);
    // A provider the registry has no model for.
    const none = try cmds.execute(ctx, .subagents_refresh_provider_models, "nope");
    try std.testing.expect(none.is_error);
    try expectText(none, "No models found in the current registry for provider 'nope'.");
}

fn expectText(reply: cmds.Reply, want: []const u8) !void {
    try std.testing.expectEqualStrings(want, reply.text);
}

/// One model of a catalog on disk, with the fields the selection reads.
fn catalogModel(a: std.mem.Allocator, id: []const u8, rank: i64, price: f64, window: u64, cap: u64, status: []const u8, heuristic_only: bool) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"id":"{s}","fullId":"acme/{s}","observed":{{"availableInRegistry":true,"reasoning":true,"thinkingLevels":["off"],"contextWindow":{d},"maxTokens":{d},"cost":{{"input":{d},"output":0}},"probe":{{"status":"{s}","checkedAt":"x"}}}},"derived":{{"profileRank":{d},"costTier":"cheap","qualityTier":"weak","latencyTier":"fast","recommendedRoleTier":"cheap","recommendedAgents":["scout"],"classificationSources":[{s}]}},"warnings":[],"notes":[]}}
    , .{ id, id, window, cap, price, status, rank, if (heuristic_only) "\"heuristic-name\"" else "\"official-metadata\",\"heuristic-name\"" });
}

test "P20-C /subagents-generate-profiles picks the quota and quality models out of the catalog" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var ctx = fixture.ctx();
    ctx.registry = &acme_registry;
    // The catalog is fresh, so no probe runs; the stub would fail the test if
    // one did.
    ctx.probe = try installProbe(&fixture, .{ .exit_code = 9, .stderr = "probe must not run" });
    // Ranked a, b, d, c, e, f. `c` costs less than `d`, ranks above it and is
    // no smaller, so `d` is dropped; `f` failed its probe.
    const now = pi_format.isoFromUnixMs(iog.unixMilli());
    const body = try std.fmt.allocPrint(a, "{{\"provider\":\"acme\",\"refreshedAt\":\"{s}\",\"maxAgeDays\":7,\"sources\":[],\"models\":[{s},{s},{s},{s},{s},{s}]}}", .{
        now[0..],
        try catalogModel(a, "a", 100, 1, 1000, 100, "ok", true),
        try catalogModel(a, "b", 200, 2, 2000, 200, "ok", false),
        try catalogModel(a, "d", 250, 5, 1500, 150, "skipped", false),
        try catalogModel(a, "c", 300, 3, 3000, 300, "ok", false),
        try catalogModel(a, "e", 400, 4, 4000, 400, "ok", false),
        try catalogModel(a, "f", 500, 9, 5000, 500, "auth", false),
    });
    try fixture.write("agent/profiles/pi-subagents/providers/acme.models.json", body);
    const reply = try cmds.execute(ctx, .subagents_generate_profiles, "acme");
    try std.testing.expect(!reply.is_error);
    const root = try std.fs.path.join(a, &.{ fixture.agent_dir, "profiles", "pi-subagents" });
    const catalog_path = try std.fs.path.join(a, &.{ root, "providers", "acme.models.json" });
    const quota_path = try std.fs.path.join(a, &.{ root, "acme.quota.json" });
    const quality_path = try std.fs.path.join(a, &.{ root, "acme.quality.json" });
    const want = try std.fmt.allocPrint(a,
        \\Generated subagent profiles
        \\Provider: acme
        \\Catalog: {s}
        \\Quota: {s}
        \\  cheap=acme/a
        \\  medium=acme/b
        \\  strong=acme/b
        \\Quality: {s}
        \\  cheap=acme/b
        \\  medium=acme/c
        \\  strong=acme/e
        \\Warning: generated profiles depend on heuristic-only classification for 1 selected model.
    , .{ catalog_path, quota_path, quality_path });
    try expectText(reply, want);
    // The two files: the package's six overrides, written as `JSON.stringify(_, null, 2)`.
    const quota = try fixture.read("agent/profiles/pi-subagents/acme.quota.json");
    try std.testing.expectEqualStrings(
        \\{
        \\  "subagents": {
        \\    "agentOverrides": {
        \\      "scout": {
        \\        "model": "acme/a"
        \\      },
        \\      "delegate": {
        \\        "model": "acme/a"
        \\      },
        \\      "researcher": {
        \\        "model": "acme/b"
        \\      },
        \\      "worker": {
        \\        "model": "acme/b"
        \\      },
        \\      "reviewer": {
        \\        "model": "acme/b"
        \\      },
        \\      "oracle": {
        \\        "model": "acme/b"
        \\      }
        \\    }
        \\  }
        \\}
        \\
    , quota);
    const quality = try parseFile(&fixture, "agent/profiles/pi-subagents/acme.quality.json");
    const overrides = quality.object.get("subagents").?.object.get("agentOverrides").?.object;
    try std.testing.expectEqualStrings("acme/b", overrides.get("scout").?.object.get("model").?.string);
    try std.testing.expectEqualStrings("acme/c", overrides.get("researcher").?.object.get("model").?.string);
    try std.testing.expectEqualStrings("acme/e", overrides.get("oracle").?.object.get("model").?.string);
    // The profiles are listed, and the probe never ran.
    const listed = try cmds.execute(ctx, .subagents_profiles, "");
    try expectText(listed, "Subagent profiles\n\nacme.quality\nacme.quota");
    try std.testing.expectEqualStrings("", try probeLog(&fixture));
    // A provider whose models all failed their probe has nothing to pick.
    const dead = try std.fmt.allocPrint(a, "{{\"provider\":\"acme\",\"refreshedAt\":\"{s}\",\"models\":[{s}]}}", .{ now[0..], try catalogModel(a, "f", 500, 9, 5000, 500, "timeout", false) });
    try fixture.write("agent/profiles/pi-subagents/providers/acme.models.json", dead);
    const empty = try cmds.execute(ctx, .subagents_generate_profiles, "acme");
    try std.testing.expect(empty.is_error);
    try expectText(empty, "Provider 'acme' has no usable models after filtering.");
    // The usage line and the name check are the package's.
    try expectText(try cmds.execute(ctx, .subagents_generate_profiles, ""), "Usage: /subagents-generate-profiles <provider>");
    try expectText(try cmds.execute(ctx, .subagents_generate_profiles, "../x"), "Provider must be a safe file name using only letters, numbers, dots, underscores, and hyphens.");
}

test "P20-C /subagents-check-profile probes every model the profile names, once each" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var ctx = fixture.ctx();
    ctx.registry = &acme_registry;
    ctx.probe = try installProbe(&fixture, .{ .stdout = "OK\n" });
    try fixture.write("agent/profiles/pi-subagents/fast.json",
        \\{"subagents":{"agentOverrides":{"worker":{"model":" acme/m1:high "},"scout":{"model":"acme/ghost"},"reviewer":{"model":"acme/m1:high"},"oracle":{"thinking":"high"}}}}
    );
    const reply = try cmds.execute(ctx, .subagents_check_profile, "fast");
    const file_path = try std.fs.path.join(a, &.{ fixture.agent_dir, "profiles", "pi-subagents", "fast.json" });
    const want = try std.fmt.allocPrint(a,
        \\Subagent profile check
        \\Profile: fast
        \\File: {s}
        \\
        \\worker → acme/m1:high — registry ok; probe ok (OK)
        \\scout → acme/ghost — registry missing; probe ok (OK)
        \\reviewer → acme/m1:high — registry ok; probe ok (OK)
    , .{file_path});
    try expectText(reply, want);
    // `acme/m1:high` is probed once (the second use is the cached answer), and
    // a model the registry does not know is probed as it was written.
    try expectProbes(&fixture, &.{ "acme/m1:high", "acme/ghost" });

    // A probe that fails says why, in the package's statuses.
    try fixture.write("agent/profiles/pi-subagents/one.json", "{\"subagents\":{\"agentOverrides\":{\"worker\":{\"model\":\"acme/m2\"}}}}");
    const bin = try std.fs.path.join(a, &.{ fixture.root, "bin" });
    const log = try std.fs.path.join(a, &.{ bin, "pi.log" });
    const stub_exe = try iog.realpathAlloc(a, iog.cwd(), build_options.stub_cli_path);
    _ = stub_exe;
    try stub_fixture.update(a, fixture.tmp.dir, "bin", bin, "pi", log, .{ .exit_code = 1, .stderr = "Invalid API key\nsecond line" });
    const auth = try cmds.execute(ctx, .subagents_check_profile, "one");
    try std.testing.expect(std.mem.endsWith(u8, auth.text, "worker → acme/m2 — registry ok; probe auth (Invalid API key)"));
    try stub_fixture.update(a, fixture.tmp.dir, "bin", bin, "pi", log, .{ .exit_code = 2, .stderr = "model not found" });
    const gone = try cmds.execute(ctx, .subagents_check_profile, "one");
    try std.testing.expect(std.mem.endsWith(u8, gone.text, "probe unavailable (model not found)"));
    try stub_fixture.update(a, fixture.tmp.dir, "bin", bin, "pi", log, .{ .exit_code = 3, .stderr = "boom" });
    const broke = try cmds.execute(ctx, .subagents_check_profile, "one");
    try std.testing.expect(std.mem.endsWith(u8, broke.text, "probe error (boom)"));
    // A probe that runs past its timeout is killed and reported as one.
    try stub_fixture.update(a, fixture.tmp.dir, "bin", bin, "pi", log, .{ .sleep_ms = 3000 });
    ctx.probe.timeout_ms = 300;
    const slow = try cmds.execute(ctx, .subagents_check_profile, "one");
    try std.testing.expect(std.mem.endsWith(u8, slow.text, "probe timeout (Probe exited with code unknown.)"));
    // The profile checks of the package: an unknown profile and the usage line.
    try expectText(try cmds.execute(ctx, .subagents_check_profile, "ghost"), "Profile not found: ghost");
    try expectText(try cmds.execute(ctx, .subagents_check_profile, ""), "Usage: /subagents-check-profile <name>");
}

// ---------------------------------------------------------------------------
// The probe against the run's configured provider, over pz's stub model server
// ---------------------------------------------------------------------------

const e2e = @import("pi_provider_e2e_test.zig");
const http_mock = @import("../test/http_mock.zig");
const builtin = @import("builtin");

/// The SSE a chat-completions provider answers with: `OK` and the end of the
/// reply.
const chat_ok_sse =
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{\"content\":\"OK\"}}]}\n\n" ++
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[]," ++
    "\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":1,\"total_tokens\":12}}\n\n" ++
    "data: [DONE]\n\n";

test "P20-C /subagents-check-profile reaches the run's provider over the stub model server" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try e2e.Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{}");
    const resps = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = chat_ok_sse,
    }};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    // The run's provider: one the profile's `models.json` declares, over the
    // stub's endpoint, with a fake key.
    const models = try std.mem.concat(alloc, u8, &.{
        "{\"providers\":{\"stub\":{\"baseUrl\":\"",
        url,
        "\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{\"id\":\"stub-chat\"}]}}}",
    });
    defer alloc.free(models);
    try profile.writeModels(models);
    try iog.makePath(tmp.dir, "home/.pi/agent/profiles/pi-subagents");
    try iog.writeFile(tmp.dir, "home/.pi/agent/profiles/pi-subagents/live.json", "{\"subagents\":{\"agentOverrides\":{\"worker\":{\"model\":\"stub/stub-chat\"}}}}");

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = try iog.realpathAlloc(a, iog.cwd(), build_options.pz_bin_path);
    // The probe's process is the run's own binary with the profile as its home,
    // exactly as `PROV` runs it (`pi_provider_e2e_test.zig`).
    var overlay: std.ArrayListUnmanaged(cmds.paths.EnvVar) = .empty;
    try overlay.append(a, .{ .name = "HOME", .value = profile.home });
    try overlay.append(a, .{ .name = "PZ_SKIP_VERSION_CHECK", .value = "1" });
    try overlay.append(a, .{ .name = "PI_CODING_AGENT_DIR", .value = null });
    try overlay.append(a, .{ .name = "PZ_NATIVE", .value = null });
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP" }) |name| try overlay.append(a, .{ .name = name, .value = profile.home });
    }
    const registry = [_]prof.RegistryModel{.{ .provider = "stub", .id = "stub-chat" }};
    var ctx: cmds.Ctx = .{ .alloc = a, .cwd = profile.cwd, .agent_dir = profile.agent };
    ctx.registry = &registry;
    ctx.probe = .{ .exe = exe, .env = overlay.items, .timeout_ms = 60_000 };

    const thread = try server.spawn();
    const reply = try cmds.execute(ctx, .subagents_check_profile, "live");
    try server.join(thread);

    const file_path = try std.fs.path.join(a, &.{ profile.agent, "profiles", "pi-subagents", "live.json" });
    const want = try std.fmt.allocPrint(a, "Subagent profile check\nProfile: live\nFile: {s}\n\nworker → stub/stub-chat — registry ok; probe ok (OK)", .{file_path});
    try std.testing.expectEqualStrings(want, reply.text);
    // The stub provider saw one request, for the probe's prompt, with the
    // profile's key.
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "sk-fake") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "Reply with exactly") != null);
}

// ---------------------------------------------------------------------------
// /subagents-watchdog (`register-main.js`, `runtime.js`, `review.js`)
// ---------------------------------------------------------------------------

const wd = cmds.wd;
const wds = @import("subagent_watchdog_settings.zig");

fn watchdogCtx(fixture: *Fixture) !cmds.Ctx {
    var ctx = fixture.ctx();
    ctx.current_model = "acme/m2";
    ctx.thinking_level = "high";
    // The project is where the nearest `.pi` directory says, so the sources
    // the status lists do not depend on where the test tree sits.
    try fixture.write("project/.pi/.keep", "");
    return ctx;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\nmissing: {s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "P20-C /subagents-watchdog prints the status, and on, off and the session override change what it says" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    const ctx = try watchdogCtx(&fixture);
    const user_path = try std.fs.path.join(a, &.{ fixture.agent_dir, "settings.json" });
    const project_path = try std.fs.path.join(a, &.{ fixture.cwd, ".pi", "settings.json" });
    const status = try cmds.execute(ctx, .subagents_watchdog, "");
    const want = try std.fmt.allocPrint(a,
        \\Subagent watchdog
        \\Main: off (default off)
        \\Runtime: idle
        \\Review trigger: repo edits only
        \\Main clarification: off
        \\Scope context: on
        \\Cadence: boundary only
        \\LSP diagnostics: off · disabled
        \\Session override: none
        \\Main model: current session (acme/m2)
        \\Main thinking: current session (high)
        \\Children: off · model current child session · thinking current child session
        \\Watchdog recommendation unavailable (No authenticated strong complementary watchdog model was found for acme/m2. Configure access to Opus 4.8 or GPT 5.5, then run the recommendation again.)
        \\Agent-end timeout: 30000ms
        \\Stalemate: 0/3
        \\Rules: none
        \\Review model call: real model review
        \\
        \\Config: ok
        \\Sources:
        \\- user {s}: not found
        \\- project {s}: not found
        \\
        \\Model commands:
        \\- /subagents-watchdog recommend-model
        \\- /subagents-watchdog model recommended (saves to user settings, not project settings)
        \\- /subagents-watchdog model <provider/model[:thinking]>
        \\- /subagents-watchdog model inherit
        \\- /subagents-watchdog session model recommended
        \\Agent action: subagent({{ action: "watchdog.configure", model: "recommended", scope: "session" }})
    , .{ user_path, project_path });
    try cmds.expectReply(status, want);
    try cmds.expectReply(try cmds.execute(ctx, .subagents_watchdog, "status"), want);

    // `on` saves to the user's settings: the watchdog's own switch, then the
    // main watchdog's.
    const on = try cmds.execute(ctx, .subagents_watchdog, "on");
    try cmds.expectReply(on, try std.fmt.allocPrint(a, "Subagent watchdog on saved to user settings.\nUpdated: {s}\nMain now: on", .{user_path}));
    try std.testing.expectEqualStrings(
        \\{
        \\  "subagents": {
        \\    "watchdog": {
        \\      "enabled": true,
        \\      "main": {
        \\        "enabled": true
        \\      }
        \\    }
        \\  }
        \\}
        \\
    , try fixture.read("agent/settings.json"));
    const after_on = (try cmds.execute(ctx, .subagents_watchdog, "status")).text;
    try expectContains(after_on, "\nMain: on\n");
    try expectContains(after_on, "\nLSP diagnostics: on · skipped\n");
    // The project's settings are a patch over the user's.
    try fixture.write("project/.pi/settings.json", "{\"subagents\":{\"watchdog\":{\"cadence\":{\"everyNTools\":5},\"stalemateRepeats\":2,\"children\":{\"enabled\":true,\"model\":\"acme/m1:low\",\"overrides\":{\"reviewer\":{\"enabled\":false}}}}}}");
    const layered = (try cmds.execute(ctx, .subagents_watchdog, "status")).text;
    try expectContains(layered, "\nCadence: every 5 tools + boundary\n");
    try expectContains(layered, "\nStalemate: 0/2\n");
    try expectContains(layered, "\nChildren: on · model acme/m1 · thinking current child session · overrides reviewer off\n");
    try expectContains(layered, try std.fmt.allocPrint(a, "\n- project {s}: found\n", .{project_path}));
    // The session override changes nothing on disk.
    const session_off = try cmds.execute(ctx, .subagents_watchdog, "session off");
    try std.testing.expect(std.mem.startsWith(u8, session_off.text, "Subagent watchdog session override: off.\nNo settings files were changed.\n\nSubagent watchdog\nMain: off\n"));
    try expectContains(session_off.text, "\nSession override: off\n");
    const off = try cmds.execute(ctx, .subagents_watchdog, "off");
    try cmds.expectReply(off, try std.fmt.allocPrint(a, "Subagent watchdog off saved to user settings.\nUpdated: {s}\nMain now: off (session override off)", .{user_path}));
    // A broken settings file disables the watchdog and says why.
    try fixture.write("project/.pi/settings.json", "{\"subagents\":{\"watchdog\":{\"cadence\":{\"everyNTools\":2}}}}");
    const broken = (try cmds.execute(ctx, .subagents_watchdog, "status")).text;
    try expectContains(broken, try std.fmt.allocPrint(a, "\n\nConfig errors:\n- Watchdog settings in '{s}' have invalid 'subagents.watchdog.cadence.everyNTools'; expected null or an integer >= 5.\nWatchdog is disabled until the config is fixed.\nSources:\n", .{project_path}));
    // The test command renders a warning the way Pi does, and the usage line is the package's.
    try fixture.write("project/.pi/settings.json", "{}");
    const test_reply = try cmds.execute(ctx, .subagents_watchdog, "test blocker high Claims tests passed without running them");
    try cmds.expectReply(test_reply, "Subagent watchdog Blocker (displayed): Claims tests passed without running them\nEvidence: Manual /subagents-watchdog test blocker message from the main session.\nRecommended action: Verify the renderer and transcript delivery.\nImportance: High · Category: Other · Source: main");
    const concern = try cmds.execute(ctx, .subagents_watchdog, "test concern low a nit");
    try expectContains(concern.text, "Subagent watchdog Concern (displayed): a nit\n");
    try expectContains(concern.text, "\nRecommended action: Verify the renderer and transcript delivery; decide manually whether any action is needed.\nImportance: Low ");
    const last = (try cmds.execute(ctx, .subagents_watchdog, "")).text;
    try expectContains(last, "\nLast warning: concern · displayed · a nit\n");
    const usage = try cmds.execute(ctx, .subagents_watchdog, "frobnicate");
    try std.testing.expect(usage.is_error);
    try cmds.expectReply(usage, "Usage: /subagents-watchdog [status|on|off|session on|session off|recommend-model|model recommended|model <provider/model[:thinking]>|model inherit|thinking off|minimal|low|medium|high|xhigh|max|thinking inherit|session model recommended|check|test concern|blocker low|medium|high <text>]");
}

test "P20-C /subagents-watchdog recommends a model, saves it and checks it against the registry" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var ctx = try watchdogCtx(&fixture);
    const registry = [_]prof.RegistryModel{
        .{ .provider = "anthropic", .id = "claude-opus-4-8", .reasoning = true },
        .{ .provider = "openai-codex", .id = "gpt-5.5", .reasoning = true },
        .{ .provider = "acme", .id = "m2" },
    };
    ctx.registry = &registry;
    ctx.current_model = "openai-codex/gpt-5.5";
    const user_path = try std.fs.path.join(a, &.{ fixture.agent_dir, "settings.json" });
    // The session runs GPT 5.5, so the strong complement is Opus 4.8.
    const recommend = try cmds.execute(ctx, .subagents_watchdog, "recommend-model");
    try cmds.expectReply(recommend,
        \\Subagent watchdog recommended model
        \\Current session: current session (openai-codex/gpt-5.5)
        \\Recommended: anthropic/claude-opus-4-8:high
        \\Reason: Use Opus 4.8 with thinking high as a strong independent watchdog for openai-codex/gpt-5.5.
        \\
        \\Apply for this session:
        \\/subagents-watchdog session model recommended
        \\
        \\Save as your user default (affects other projects without overrides; does not change project settings):
        \\/subagents-watchdog model recommended
    );
    // Saving it writes the user's settings and leaves the switch alone.
    const saved = try cmds.execute(ctx, .subagents_watchdog, "model recommended");
    try std.testing.expect(std.mem.startsWith(u8, saved.text, try std.fmt.allocPrint(a, "Subagent watchdog model saved to user settings: anthropic/claude-opus-4-8:high (Opus 4.8). Project and session overrides still take precedence.\nUpdated: {s}\nMain now: off\nRun /subagents-watchdog on if the watchdog is still off.\n\nSubagent watchdog\n", .{user_path})));
    try std.testing.expectEqualStrings(
        \\{
        \\  "subagents": {
        \\    "watchdog": {
        \\      "main": {
        \\        "model": "anthropic/claude-opus-4-8",
        \\        "thinking": "high"
        \\      }
        \\    }
        \\  }
        \\}
        \\
    , try fixture.read("agent/settings.json"));
    const status = (try cmds.execute(ctx, .subagents_watchdog, "status")).text;
    try expectContains(status, "\nMain model: anthropic/claude-opus-4-8 (configured)\nMain thinking: high\n");
    try expectContains(status, "\nKeep configured watchdog: anthropic/claude-opus-4-8:high\n");
    try cmds.expectReply(try cmds.execute(ctx, .subagents_watchdog, "check"),
        \\Subagent watchdog config check
        \\
        \\Config: ok
        \\Main model: anthropic/claude-opus-4-8 auth ok
        \\Main thinking: high
        \\LSP diagnostics: off · disabled
        \\Keep configured watchdog: anthropic/claude-opus-4-8:high
    );
    // The thinking level, alone.
    const thinking = try cmds.execute(ctx, .subagents_watchdog, "thinking medium");
    try std.testing.expect(std.mem.startsWith(u8, thinking.text, try std.fmt.allocPrint(a, "Subagent watchdog thinking saved: medium.\nUpdated: {s}\n\nSubagent watchdog\n", .{user_path})));
    try expectContains(try fixture.read("agent/settings.json"), "\"thinking\": \"medium\"");
    try cmds.expectReply(try cmds.execute(ctx, .subagents_watchdog, "thinking loud"), "Subagent watchdog thinking\n\nUnsupported watchdog thinking 'loud' from /subagents-watchdog thinking; expected off, minimal, low, medium, high, xhigh, max, false, or inherit.\nNo settings files were changed.");
    // A model the registry does not hold.
    try cmds.expectReply(try cmds.execute(ctx, .subagents_watchdog, "model nowhere/x"), "Subagent watchdog model\n\nWatchdog model 'nowhere/x' was not found as 'nowhere/x'.\nNo settings files were changed.");
    try cmds.expectReply(try cmds.execute(ctx, .subagents_watchdog, "model plain"), "Subagent watchdog model\n\nWatchdog model 'plain' did not resolve to provider/model. Use a provider-qualified model such as openai-codex/gpt-5.5:high or anthropic/claude-opus-4-8:high.\nNo settings files were changed.");
    // A model with a thinking suffix is saved with it, and `inherit` clears both.
    const explicit = try cmds.execute(ctx, .subagents_watchdog, "model acme/m2:low");
    try expectContains(explicit.text, "saved to user settings: acme/m2:low. ");
    try expectContains(try fixture.read("agent/settings.json"), "\"model\": \"acme/m2\",\n        \"thinking\": \"low\"");
    const inherit = try cmds.execute(ctx, .subagents_watchdog, "model inherit");
    try expectContains(inherit.text, "saved to user settings: current session model and thinking. ");
    try expectContains(inherit.text, "\nThe watchdog now inherits the current session model and thinking.\n");
    try std.testing.expectEqualStrings("{\n  \"subagents\": {\n    \"watchdog\": {\n      \"main\": {}\n    }\n  }\n}\n", try fixture.read("agent/settings.json"));
    // The session override: the model is the session's, and nothing is written.
    const before = try fixture.read("agent/settings.json");
    const session = try cmds.execute(ctx, .subagents_watchdog, "session model recommended");
    try std.testing.expect(std.mem.startsWith(u8, session.text, "Subagent watchdog session model: anthropic/claude-opus-4-8:high (Opus 4.8).\nNo settings files were changed.\n\nSubagent watchdog\n"));
    try expectContains(session.text, "\nMain model: anthropic/claude-opus-4-8 (session override)\nMain thinking: high\n");
    try std.testing.expectEqualStrings(before, try fixture.read("agent/settings.json"));
    // Without Opus 4.8 or GPT 5.5 there is nothing to recommend.
    _ = try cmds.execute(ctx, .subagents_watchdog, "session model inherit");
    ctx.registry = registry[2..];
    ctx.current_model = "acme/m2";
    try cmds.expectReply(try cmds.execute(ctx, .subagents_watchdog, "recommend-model"), "Subagent watchdog recommended model\n\nNo authenticated strong complementary watchdog model was found for acme/m2. Configure access to Opus 4.8 or GPT 5.5, then run the recommendation again.");
}

test "P20-C the emission guard turns away empty, repeated and over-budget findings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var guard = wd.Guard{ .max_warnings = 2 };
    const base = wds.Warning{ .severity = .concern, .importance = .high, .summary = "Tests were not run", .evidence = "No test command in the log", .recommended_action = "Run them" };
    try std.testing.expect((try guard.evaluate(a, base, null)).accepted);
    // One update accepts one finding: a second, different finding in the same update is refused.
    var other = base;
    other.summary = "Another thing";
    const second = try guard.evaluate(a, other, null);
    try std.testing.expect(!second.accepted);
    try std.testing.expectEqualStrings("update-budget", second.reason);
    guard.startModelUpdate();
    // The same finding is a duplicate unless it escalates to a blocker.
    const dup = try guard.evaluate(a, .{ .severity = .concern, .importance = .high, .summary = "TESTS were not run!", .evidence = "No test command in the log.", .recommended_action = "Run them" }, null);
    try std.testing.expect(!dup.accepted);
    try std.testing.expectEqualStrings("duplicate", dup.reason);
    var blocker = base;
    blocker.severity = .blocker;
    try std.testing.expect((try guard.evaluate(a, blocker, null)).accepted);
    // A repeat is let through when the caller allows that identity.
    guard.startModelUpdate();
    var scratch = wd.Guard{};
    const identity = (try scratch.evaluate(a, blocker, null)).identity;
    const repeat = try guard.evaluate(a, blocker, identity);
    try std.testing.expect(repeat.accepted);
    // Content-free text is refused, and the budget caps new findings.
    guard.startModelUpdate();
    try std.testing.expectEqualStrings("content-free", (try guard.evaluate(a, .{ .severity = .concern, .importance = .low, .summary = "LGTM", .evidence = "x", .recommended_action = "y" }, null)).reason);
    guard.startModelUpdate();
    try std.testing.expect((try guard.evaluate(a, other, null)).accepted);
    guard.startModelUpdate();
    var third = base;
    third.summary = "Third";
    try std.testing.expectEqualStrings("max-warnings", (try guard.evaluate(a, third, null)).reason);
}

/// A scripted review: what each review does, and what the runtime showed.
const Fake = struct {
    alloc: std.mem.Allocator,
    steps: []const Step = &.{},
    next: usize = 0,
    deltas: std.ArrayListUnmanaged([]const u8) = .empty,
    shown: std.ArrayListUnmanaged(Shown) = .empty,
    questions: std.ArrayListUnmanaged([]const u8) = .empty,
    callback_failure: ?anyerror = null,
    key: []const u8 = "k0",
    /// The keys the signature returns, one per read: a repo that changes
    /// between the baseline and the boundary (a launched child that edits a
    /// file). Empty uses `key` for every read.
    key_script: []const []const u8 = &.{},
    reads: usize = 0,
    paths: []const []const u8 = &.{"a.zig"},
    use_signature: bool = true,

    const Step = union(enum) { warn: wds.Warning, clean, timeout, failed: []const u8, stopped: []const u8, clarify: Clarification };
    const Clarification = struct { question: []const u8, evidence: []const u8 };
    const Shown = struct { warning: wds.Warning, user_only: bool, delivery: wd.Delivery };

    fn review(context: ?*anyopaque, rt: *wd.Runtime, req: wd.ReviewRequest) wd.ReviewResult {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.deltas.append(self.alloc, self.alloc.dupe(u8, req.delta) catch return .timeout) catch return .timeout;
        const step = self.steps[self.next];
        self.next += 1;
        switch (step) {
            .warn => |w| {
                _ = rt.acceptWarning(req.epoch, req.review_id, w) catch false;
                return .{ .done = .{ .stop_reason = "stop" } };
            },
            .clean => return .{ .done = .{ .stop_reason = "stop" } },
            .timeout => return .timeout,
            .failed => |message| return .{ .failed = message },
            .stopped => |message| return .{ .done = .{ .stop_reason = "error", .error_message = message } },
            .clarify => |c| return .{ .done = .{ .stop_reason = "stop", .clarification = .{ .question = c.question, .evidence = c.evidence } } },
        }
    }

    fn showWarning(context: ?*anyopaque, w: wds.Warning, how: wd.Delivery) void {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.shown.append(self.alloc, .{ .warning = w, .user_only = false, .delivery = how }) catch {};
    }

    fn showUserWarning(context: ?*anyopaque, w: wds.Warning) void {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.shown.append(self.alloc, .{ .warning = w, .user_only = true, .delivery = .{} }) catch {};
    }

    fn signature(context: ?*anyopaque, _: std.mem.Allocator, cwd: []const u8) ?wd.ChangeSignature {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        if (!self.use_signature) return null;
        var key = self.key;
        if (self.key_script.len != 0) {
            key = self.key_script[@min(self.reads, self.key_script.len - 1)];
            self.reads += 1;
        }
        return .{ .root = cwd, .key = key, .changed_paths = self.paths };
    }

    fn hooks(self: *Fake) wd.Hooks {
        return .{
            .context = self,
            .review = review,
            .display_warning = showWarning,
            .display_user_warning = showUserWarning,
            .change_signature = signature,
        };
    }
};

const edit_turn =
    \\{"type":"turn_end","message":{"role":"assistant","content":[{"type":"text","text":"Edited the file."}],"stopReason":"stop"},"toolResults":[{"role":"toolResult","toolName":"edit","content":[{"type":"text","text":"ok"}],"details":{"diff":"-a\n+b"}}]}
;

fn parseEvent(a: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, a, bytes, .{})).value;
}

fn finding(summary: []const u8, importance: wds.Importance, severity: wds.Severity) wds.Warning {
    return .{ .severity = severity, .importance = importance, .category = "test-gap", .summary = summary, .evidence = "The log shows no test command.", .recommended_action = "Run the focused test." };
}

test "P20-C the main watchdog reviews a changed repo at the end of a turn and routes the finding by importance" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try fixture.write("agent/settings.json", "{\"subagents\":{\"watchdog\":{\"enabled\":true}}}");
    var fake = Fake{ .alloc = a };
    const same = finding("Claims tests passed without running them", .high, .blocker);
    fake.steps = &.{ .{ .warn = same }, .{ .warn = same }, .{ .warn = same }, .{ .warn = finding("A nit worth a note", .low, .concern) }, .clean };
    const rt = try wd.Runtime.init(std.testing.allocator, fixture.agent_dir, fixture.cwd, fake.hooks());
    defer rt.deinit();
    const event = try parseEvent(a, edit_turn);

    // A turn that changed the repo is reviewed once; a second end of turn on the
    // same state is not.
    try rt.beforeAgentStart("add the feature", fixture.cwd);
    fake.key = "k1";
    try rt.turnEnd(event, fixture.cwd);
    try std.testing.expectEqual(wd.Status.queued, rt.snapshot(null).status);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);
    const delta = fake.deltas.items[0];
    try expectContains(delta, "Current scope:");
    try expectContains(delta, "Scope prompt 1 (");
    try expectContains(delta, "\nadd the feature");
    try expectContains(delta, "Changed repo paths:\n- a.zig");
    try expectContains(delta, "User prompt:\nadd the feature");
    try expectContains(delta, "Assistant:\nEdited the file.\nAssistant stop: stop");
    try expectContains(delta, "Tool result: edit\nDiff:\n-a\n+b");
    try std.testing.expectEqual(@as(usize, 1), fake.shown.items.len);
    try std.testing.expect(!fake.shown.items[0].user_only);
    try std.testing.expectEqualStrings("displayed", fake.shown.items[0].warning.state.?);
    try std.testing.expect(fake.shown.items[0].delivery.trigger_turn == null);
    try std.testing.expectEqual(wd.Status.idle, rt.snapshot(null).status);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);

    // The same finding from the next two boundaries is a stalemate: shown held,
    // and no turn is triggered for it.
    fake.key = "k2";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(u64, 2), rt.snapshot(null).boundary_repeats);
    try std.testing.expectEqualStrings("displayed", fake.shown.items[1].warning.state.?);
    fake.key = "k3";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    const snap = rt.snapshot(null);
    try std.testing.expect(snap.stalemate);
    try std.testing.expectEqual(@as(u64, 3), snap.boundary_repeats);
    try std.testing.expectEqualStrings("stalemate", fake.shown.items[2].warning.state.?);
    try std.testing.expectEqual(@as(?bool, false), fake.shown.items[2].delivery.trigger_turn);
    const held = try wds.warningRenderText(a, fake.shown.items[2].warning);
    try expectContains(held, "Subagent watchdog Blocker (stalemate): Claims tests passed without running them\n");
    try expectContains(held, "\nSame warning 3 times in a row; the watchdog stopped continuing the run.");
    const status = try wd.buildStatus(a, snap, .{});
    try expectContains(status, "\nStalemate: 3/3 · stopped\n");
    try expectContains(status, "\nChanged paths: a.zig\n");
    try expectContains(status, "\nLast warning: blocker · stalemate · Claims tests passed without running them\n");

    // The next prompt starts over; a low-importance finding is for the user alone.
    try rt.beforeAgentStart("tidy up", fixture.cwd);
    try std.testing.expect(!rt.snapshot(null).stalemate);
    fake.key = "k4";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 4), fake.shown.items.len);
    try std.testing.expect(fake.shown.items[3].user_only);
    // A clean review shows nothing.
    fake.key = "k5";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 4), fake.shown.items.len);
    try std.testing.expectEqual(@as(usize, 5), fake.deltas.items.len);
}

test "P20-C the main watchdog reviews on a cadence, gives up on a slow review and reports a failed one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try fixture.write("agent/settings.json", "{\"subagents\":{\"watchdog\":{\"enabled\":true,\"cadence\":{\"everyNTools\":5}}}}");
    var fake = Fake{ .alloc = a };
    fake.steps = &.{ .{ .warn = finding("The edit skipped the lockfile", .high, .concern) }, .timeout, .{ .failed = "boom" }, .{ .stopped = "provider said no" } };
    const rt = try wd.Runtime.init(std.testing.allocator, fixture.agent_dir, fixture.cwd, fake.hooks());
    defer rt.deinit();
    const event = try parseEvent(a, edit_turn);

    // Every fifth tool result is reviewed in the middle of the run, and the
    // finding is steered to the model.
    try rt.beforeAgentStart("add the feature", fixture.cwd);
    try rt.turnEnd(event, fixture.cwd);
    for (0..4) |_| try rt.toolResult(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 0), fake.deltas.items.len);
    try rt.toolResult(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);
    try std.testing.expectEqual(@as(usize, 1), fake.shown.items.len);
    try std.testing.expectEqual(wd.DeliverAs.steer, fake.shown.items[0].delivery.deliver_as);
    // A review that runs past its deadline marks the run stale.
    try rt.beforeAgentStart("second", fixture.cwd);
    fake.key = "k1";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    var snap = rt.snapshot(null);
    try std.testing.expectEqual(wd.Status.stale, snap.status);
    try std.testing.expectEqual(@as(u64, 1), snap.stale_reviews);
    try expectContains(try wd.buildStatus(a, snap, .{}), "\nRuntime: stale\n");
    // A review that fails, and one that stops with an error.
    try rt.beforeAgentStart("third", fixture.cwd);
    fake.key = "k2";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    snap = rt.snapshot(null);
    try std.testing.expectEqual(wd.Status.failed, snap.status);
    try std.testing.expectEqualStrings("Watchdog review failed: boom", snap.last_error.?);
    try rt.beforeAgentStart("fourth", fixture.cwd);
    fake.key = "k3";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    snap = rt.snapshot(null);
    try std.testing.expectEqual(@as(u64, 2), snap.failed_reviews);
    try std.testing.expectEqualStrings("Watchdog review ended with stop reason 'error'. provider said no", snap.last_error.?);
    const status = try wd.buildStatus(a, snap, .{});
    try expectContains(status, "\nFailed reviews: 2\nStale reviews: 1\n");
    try expectContains(status, "\nLast error: Watchdog review ended with stop reason 'error'. provider said no\n");
}

test "P20-C the main watchdog does nothing while it is off, and without a repo it waits for an observed edit" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    var fake = Fake{ .alloc = a };
    fake.steps = &.{ .clean, .clean };
    const rt = try wd.Runtime.init(std.testing.allocator, fixture.agent_dir, fixture.cwd, fake.hooks());
    defer rt.deinit();
    const event = try parseEvent(a, edit_turn);
    // Off by default: no review.
    try rt.beforeAgentStart("p", fixture.cwd);
    fake.key = "k1";
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 0), fake.deltas.items.len);
    // On, outside a repo (no change signature): a turn without an edit is not
    // reviewed, a turn with one is.
    try fixture.write("agent/settings.json", "{\"subagents\":{\"watchdog\":{\"enabled\":true}}}");
    fake.use_signature = false;
    try rt.beforeAgentStart("p", fixture.cwd);
    const read_turn = try parseEvent(a, "{\"type\":\"turn_end\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Read it.\"}]},\"toolResults\":[{\"role\":\"toolResult\",\"toolName\":\"read\",\"content\":[{\"type\":\"text\",\"text\":\"x\"}]}]}");
    try rt.turnEnd(read_turn, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 0), fake.deltas.items.len);
    try rt.beforeAgentStart("p", fixture.cwd);
    try rt.turnEnd(event, fixture.cwd);
    try rt.agentEnd(fixture.cwd);
    try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);
}

fn runGit(a: std.mem.Allocator, dir: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    try argv.append(a, "git");
    try argv.appendSlice(a, args);
    const result = try prof.execCapture(a, argv.items, dir, &.{}, 30_000);
    if (result.code == null or result.code.? != 0) return error.GitFailed;
}

test "P20-C the change signature follows the repo's differences from HEAD and skips the ignored places" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    const repo = fixture.cwd;
    runGit(a, repo, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try runGit(a, repo, &.{ "config", "user.email", "t@example.com" });
    try runGit(a, repo, &.{ "config", "user.name", "t" });
    try fixture.write("project/a.txt", "one\n");
    try runGit(a, repo, &.{ "add", "-A" });
    try runGit(a, repo, &.{ "commit", "-q", "-m", "init" });
    const clean = (try wd.gitChangeSignature(a, repo)).?;
    try std.testing.expectEqual(@as(usize, 0), clean.changed_paths.len);
    try fixture.write("project/a.txt", "two\n");
    const edited = (try wd.gitChangeSignature(a, repo)).?;
    try std.testing.expectEqual(@as(usize, 1), edited.changed_paths.len);
    try std.testing.expectEqualStrings("a.txt", edited.changed_paths[0]);
    try std.testing.expect(!std.mem.eql(u8, clean.key, edited.key));
    // The same state has the same key; another edit has another.
    const again = (try wd.gitChangeSignature(a, repo)).?;
    try std.testing.expectEqualStrings(edited.key, again.key);
    try fixture.write("project/a.txt", "three\n");
    try std.testing.expect(!std.mem.eql(u8, edited.key, (try wd.gitChangeSignature(a, repo)).?.key));
    // New files count; the package's own artifacts and `tmp/` do not.
    try fixture.write("project/b.txt", "b\n");
    try fixture.write("project/tmp/x.txt", "x\n");
    try fixture.write("project/.pi/subagents/artifacts/y.md", "y\n");
    const more = (try wd.gitChangeSignature(a, repo)).?;
    try std.testing.expectEqual(@as(usize, 2), more.changed_paths.len);
    try std.testing.expectEqualStrings("a.txt", more.changed_paths[0]);
    try std.testing.expectEqualStrings("b.txt", more.changed_paths[1]);
}

/// The SSE of a chat-completions reply that says `answer`.
fn chatSse(a: std.mem.Allocator, answer: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, answer, .{});
    return std.fmt.allocPrint(
        a,
        "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":{s}}}}}]}}\n\n" ++
            "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}]}}\n\n" ++
            "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[],\"usage\":{{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}}}\n\n" ++
            "data: [DONE]\n\n",
        .{quoted},
    );
}

/// The SSE of a chat-completions reply that calls one tool.
fn toolSse(a: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(a, args, .{});
    return std.fmt.allocPrint(
        a,
        "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
            "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[],\"usage\":{{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}}}\n\n" ++
            "data: [DONE]\n\n",
        .{ id, name, quoted },
    );
}

/// A real provider response that tries to warn after yielding a question.
/// Both calls are in one batch, so stopping only the next provider request
/// cannot satisfy the contract.
fn mixedAskSse(a: std.mem.Allocator) ![]u8 {
    const q = try std.json.Stringify.valueAlloc(a, "{\"question\":\"Which branch is in scope?\",\"evidence\":\"The task names no branch.\"}", .{});
    const w = try std.json.Stringify.valueAlloc(a, "{\"severity\":\"blocker\",\"importance\":\"high\",\"summary\":\"Must never be displayed\",\"evidence\":\"After the question\",\"recommendedAction\":\"Stop\"}", .{});
    return std.fmt.allocPrint(
        a,
        "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"ask\",\"type\":\"function\",\"function\":{{\"name\":\"watchdog_ask\",\"arguments\":{s}}}}},{{\"index\":1,\"id\":\"after\",\"type\":\"function\",\"function\":{{\"name\":\"watchdog_warn\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
            "data: {{\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{ q, w },
    );
}

fn embeddedReview(ask: bool) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try e2e.Profile.init(alloc, &tmp);
    defer profile.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // The reviewer calls the real tools: watchdog_diff, a blocker through
    // watchdog_warn, a low concern the guard turns away, then it ends.
    const warn_args = "{\"severity\":\"blocker\",\"importance\":\"high\",\"summary\":\"Claims tests passed without running them\",\"evidence\":\"No test command appears in the tool log.\",\"recommendedAction\":\"Run the focused test before finishing.\",\"category\":\"test-gap\"}";
    const low_args = "{\"severity\":\"concern\",\"importance\":\"low\",\"summary\":\"done\",\"evidence\":\"x\",\"recommendedAction\":\"y\"}";
    const sse_headers = [_][]const u8{ "Content-Type: text/event-stream", "Connection: close" };
    const warn_resps = [_]http_mock.Response{
        .{ .status = "200 OK", .headers = &sse_headers, .body = try toolSse(a, "c1", "watchdog_diff", "{\"stat\":true}") },
        .{ .status = "200 OK", .headers = &sse_headers, .body = try toolSse(a, "c2", "watchdog_warn", warn_args) },
        .{ .status = "200 OK", .headers = &sse_headers, .body = try toolSse(a, "c3", "watchdog_warn", low_args) },
        .{ .status = "200 OK", .headers = &sse_headers, .body = try chatSse(a, "Reviewed.") },
    };
    const ask_resps = [_]http_mock.Response{
        .{ .status = "200 OK", .headers = &sse_headers, .body = try mixedAskSse(a) },
        .{ .status = "200 OK", .headers = &sse_headers, .body = try chatSse(a, "Unexpected continuation") },
    };
    const resps: []const http_mock.Response = if (ask) &ask_resps else &warn_resps;
    var server = try http_mock.Server.initSeqOwned(alloc, resps);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    try profile.writeSettings("{\"subagents\":{\"watchdog\":{\"enabled\":true,\"clarification\":true,\"main\":{\"model\":\"stub/stub-chat\",\"thinking\":\"off\"}}}}");
    const models = try std.mem.concat(alloc, u8, &.{
        "{\"providers\":{\"stub\":{\"baseUrl\":\"",
        url,
        "\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{\"id\":\"stub-chat\"}]}}}",
    });
    defer alloc.free(models);
    try profile.writeModels(models);
    try iog.makePath(tmp.dir, "home/.pi/agent");
    try iog.writeFile(tmp.dir, "home/.pi/agent/WATCHDOG.md", "Never accept an unverified test claim.");

    const exe = try iog.realpathAlloc(a, iog.cwd(), build_options.pz_bin_path);
    var overlay: std.ArrayListUnmanaged(cmds.paths.EnvVar) = .empty;
    try overlay.append(a, .{ .name = "HOME", .value = profile.home });
    try overlay.append(a, .{ .name = "PZ_SKIP_VERSION_CHECK", .value = "1" });
    try overlay.append(a, .{ .name = "PI_CODING_AGENT_DIR", .value = null });
    try overlay.append(a, .{ .name = "PZ_NATIVE", .value = null });
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP" }) |name| try overlay.append(a, .{ .name = name, .value = profile.home });
    }
    const registry = [_]prof.RegistryModel{.{ .provider = "stub", .id = "stub-chat" }};
    const Real = struct {
        env: wd.ReviewEnv,
        fake: *Fake,
        fn review(context: ?*anyopaque, rt: *wd.Runtime, req: wd.ReviewRequest) wd.ReviewResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.fake.deltas.append(self.fake.alloc, "reviewed") catch |err| return .{ .failed = @errorName(err) };
            return wd.childReview(self.env, rt, req);
        }
    };
    var fake = Fake{ .alloc = a };
    var real = Real{ .env = .{
        .models = .{ .registry = &registry, .current = .{ .provider = "stub", .id = "stub-chat" } },
        .thinking_level = "off",
        .probe = .{ .exe = exe, .env = overlay.items, .timeout_ms = 60_000 },
    }, .fake = &fake };
    var hooks = fake.hooks();
    hooks.context = &real;
    hooks.review = Real.review;
    // The display seams read the `Fake`, not the context.
    const Show = struct {
        var target: *Fake = undefined;
        fn warning(_: ?*anyopaque, w: wds.Warning, how: wd.Delivery) void {
            target.shown.append(target.alloc, .{ .warning = w, .user_only = false, .delivery = how }) catch |err| {
                target.callback_failure = err;
            };
        }
        fn user(_: ?*anyopaque, w: wds.Warning) void {
            target.shown.append(target.alloc, .{ .warning = w, .user_only = true, .delivery = .{} }) catch |err| {
                target.callback_failure = err;
            };
        }
        fn question(_: ?*anyopaque, message: []const u8) void {
            target.questions.append(target.alloc, message) catch |err| {
                target.callback_failure = err;
            };
        }
        fn signature(_: ?*anyopaque, _: std.mem.Allocator, cwd: []const u8) ?wd.ChangeSignature {
            return .{ .root = cwd, .key = target.key, .changed_paths = target.paths };
        }
    };
    Show.target = &fake;
    hooks.display_warning = Show.warning;
    hooks.display_user_warning = Show.user;
    hooks.display_clarification = if (ask) Show.question else null;
    hooks.change_signature = Show.signature;
    const rt = try wd.Runtime.init(alloc, profile.agent, profile.cwd, hooks);
    defer rt.deinit();

    const event = try parseEvent(a, edit_turn);
    try rt.beforeAgentStart("fix the parser", profile.cwd);
    fake.key = "k1";
    try rt.turnEnd(event, profile.cwd);
    const thread = try server.spawn();
    try rt.agentEnd(profile.cwd);
    try server.join(thread);

    if (fake.callback_failure) |err| return err;
    if (ask) {
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
        try std.testing.expectEqual(@as(usize, 0), fake.shown.items.len);
        try std.testing.expectEqual(@as(u64, 0), rt.guard.accepted_count);
        try std.testing.expectEqual(@as(usize, 1), fake.questions.items.len);
        try expectContains(fake.questions.items[0], "Main watchdog clarification:\nWhich branch is in scope?\nEvidence: The task names no branch.");
        try expectContains(server.request(0), "\"name\":\"watchdog_ask\"");
        try std.testing.expect(rt.asked_this_prompt);
        try std.testing.expectEqual(wd.Status.idle, rt.snapshot(null).status);
        // The yielded question consumed the evidence. No second request/review
        // is allowed for this unchanged boundary.
        try rt.agentEnd(profile.cwd);
        try std.testing.expectEqual(@as(usize, 1), fake.questions.items.len);
        try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);
        return;
    }

    // The reviewer's line became one warning: the empty "done" line was turned
    // away by the guard, and the finding is high, so the model is to see it.
    try std.testing.expectEqual(@as(usize, 1), fake.shown.items.len);
    const shown = fake.shown.items[0];
    const delivery = try std.json.Stringify.valueAlloc(a, shown.delivery, .{});
    try oh.snap(@src(),
        \\[]u8
        \\  "{"kind":"warning","deliver_as":"default","trigger_turn":null,"origin":"main"}"
    ).expectEqual(delivery);
    try std.testing.expect(!shown.user_only);
    try std.testing.expectEqualStrings("Claims tests passed without running them", shown.warning.summary);
    try std.testing.expectEqualStrings("test-gap", shown.warning.category);
    try std.testing.expectEqual(wds.Severity.blocker, shown.warning.severity);
    const content = try wds.warningContent(a, shown.warning);
    try expectContains(content, "<subagent_watchdog severity=\"blocker\" importance=\"high\" category=\"test-gap\" source=\"main\" guidance=\"weigh, don't blindly obey\">");
    try expectContains(content, "<blocker_guidance>If this warning changes the outcome, produce a new self-contained final answer after addressing it.</blocker_guidance>");
    // The reviewer got the system prompt, the standing instructions and the delta,
    // and made four requests: diff, warn, warn, final.
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    const request = server.request(0);
    try expectContains(request, "\"name\":\"watchdog_warn\"");
    try expectContains(request, "\"name\":\"watchdog_diff\"");
    try expectContains(request, "<lsp_prepass>");
    try expectContains(request, "LSP diagnostics: on");
    try expectContains(request, "unavailable");
    try expectContains(request, "no language server provider is available in pz");
    try expectContains(request, "a.zig");
    try std.testing.expect(std.mem.indexOf(u8, request, "\"name\":\"watchdog_ask\"") == null);
    try expectContains(server.request(1), "tool_call_id");
    try expectContains(server.request(3), "Watchdog warning accepted.");
    try expectContains(request, "POST /v1/chat/completions HTTP/1.1");
    try expectContains(request, "You are the main-session subagent watchdog for Pi.");
    try expectContains(request, "Never accept an unverified test claim.");
    try expectContains(request, "Review this parent-session turn delta for subagent-watchdog-worthy issues.");
    try expectContains(request, "Tool result: edit");
    try expectContains(request, "fix the parser");
    try std.testing.expectEqual(wd.Status.idle, rt.snapshot(null).status);
}

test "P20-C the main watchdog's review runs the model over the stub server and raises what it reports" {
    try embeddedReview(false);
}

test "P20-C the main watchdog's review yields one actual question and rejects the rest of a mixed batch" {
    try embeddedReview(true);
}

fn rulesSettings(fixture: *Fixture, action: []const u8) !void {
    const a = fixture.alloc();
    const body = try std.fmt.allocPrint(a,
        \\{{"subagents":{{"watchdog":{{"rules":{{"action":"{s}","roleModels":{{"worker":{{"deny":["acme/*"],"note":"worker must not use acme"}}}}}}}}}}}}
    , .{action});
    try fixture.write("agent/settings.json", body);
}

test "P20-C a launch rule with action block refuses a denied role model before any child starts" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent(); // model: acme/m2
    try rulesSettings(&fixture, "block");
    var harness = cmds.Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const fg = try cmds.execute(ctx, .run, "worker write the file");
    try std.testing.expect(fg.is_error);
    try expectContains(fg.text, "acme/m2");
    try expectContains(fg.text, "Agent 'worker' was launched with denied model 'acme/m2'.");
    const bg = try cmds.execute(ctx, .run, "worker write the file --bg");
    try std.testing.expect(bg.is_error);
    // Neither launch reached the spawner.
    try std.testing.expectEqual(@as(usize, 0), run.jobList().len);
}

test "P20-C a launch rule with action warn still launches and tells the user why" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try rulesSettings(&fixture, "warn");
    var harness = cmds.Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .run, "worker write the file");
    try std.testing.expect(!reply.is_error);
    try expectContains(reply.text, "echo:write the file");
    try expectContains(reply.text, "Agent 'worker' was launched with denied model 'acme/m2'.");
    try std.testing.expectEqual(@as(usize, 1), run.jobList().len);
}

test "P20-C a launch rule leaves an allowed role model alone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.write("agent/settings.json",
        \\{"subagents":{"watchdog":{"rules":{"action":"block","roleModels":{"worker":{"allow":["acme/m2"]}}}}}}
    );
    var harness = cmds.Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .run, "worker write the file");
    try std.testing.expect(!reply.is_error);
    try std.testing.expectEqualStrings("echo:write the file", reply.text);
}

test "P20-C a launch rule blocks a prompt-workflow chain step before its child starts" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent(); // model: acme/m2
    try fixture.scoutAgent();
    try rulesSettings(&fixture, "block");
    try fixture.write("project/.pi/prompts/first.md",
        \\---
        \\description: The first step
        \\subagent: worker
        \\---
        \\First.
    );
    try fixture.write("project/.pi/prompts/second.md",
        \\---
        \\description: The second step
        \\subagent: scout
        \\---
        \\Second {previous}
    );
    try fixture.write("project/.pi/prompts/both.md",
        \\---
        \\description: Both steps
        \\subagent: worker
        \\chain: first -> second
        \\---
        \\unused
    );
    var harness = cmds.Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .prompt_workflow, "both");
    try std.testing.expect(reply.is_error);
    try expectContains(reply.text, "Agent 'worker' was launched with denied model 'acme/m2'.");
    try std.testing.expectEqual(@as(usize, 0), run.jobList().len);
}

test "P20-C a launch rule's warning carries the rule's evidence and recommended action" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent();
    try fixture.write("agent/settings.json",
        \\{"subagents":{"watchdog":{"rules":{"action":"warn","roleModels":{"worker":{"deny":["acme/*"],"allow":["ok/a","ok/b"],"note":"n1"}}}}}}
    );
    var harness = cmds.Harness{ .mode = .echo };
    var run = subagents.Run.init(fixture.alloc(), harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    var ctx = fixture.ctx();
    ctx.run = &run;
    const reply = try cmds.execute(ctx, .run, "worker write the file");
    try std.testing.expect(!reply.is_error);
    try expectContains(reply.text, "subagents.watchdog.rules.roleModels.worker.deny matches 'acme/*'. n1");
    try expectContains(reply.text, "Use one of: ok/a, ok/b.");
}

test "P20-C launch rule (tool): the subagent tool checks the rules too, for block and warn, and bg_wait never re-launches" {
    // `rules.js:55-64` applies the rules to every launch, not only to a slash
    // command's: the package calls `applyWatchdogLaunchRules` in the foreground
    // single-child executor (`subagent-executor.js:3057`, `:3479`) and in the
    // async executor (`async-execution.js`). pz's `subagent` tool builds its
    // child inside `Run`, so the rules ride on the run.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workerAgent(); // model: acme/m2
    try rulesSettings(&fixture, "block");
    const a = fixture.alloc();
    var harness = cmds.Harness{ .mode = .echo };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    cmds.installLaunchRules(a, fixture.cwd, fixture.agent_dir, &run);
    var ctx: plugin.Ctx = .{ .alloc = a, .subagents = &run };

    // block: the tool refuses with the package's line and no child starts.
    var denied = try std.json.parseFromSlice(std.json.Value, a, "{\"agent\":\"worker\",\"model\":\"acme/m2\",\"task\":\"write the file\",\"async\":false}", .{});
    defer denied.deinit();
    var refused = try subagents.executeSubagent(&ctx, denied.value);
    defer refused.deinit(a);
    try std.testing.expect(refused.is_err);
    try std.testing.expectEqualStrings("Launch blocked by subagents.watchdog.rules: Agent 'worker' was launched with denied model 'acme/m2'.", refused.text);
    try std.testing.expectEqual(@as(usize, 0), run.jobList().len);
    try std.testing.expectEqual(@as(u64, 0), run.spawnCount());

    // warn: the child starts and the answer carries the rule's evidence.
    try fixture.write("agent/settings.json",
        \\{"subagents":{"watchdog":{"rules":{"action":"warn","roleModels":{"worker":{"deny":["acme/*"],"note":"worker must not use acme"}}}}}}
    );
    var warned_run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer warned_run.deinit();
    warned_run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    cmds.installLaunchRules(a, fixture.cwd, fixture.agent_dir, &warned_run);
    var warned_ctx: plugin.Ctx = .{ .alloc = a, .subagents = &warned_run };
    var launched = try subagents.executeSubagent(&warned_ctx, denied.value);
    defer launched.deinit(a);
    try std.testing.expect(!launched.is_err);
    try expectContains(launched.text, "Watchdog warning: Agent 'worker' was launched with denied model 'acme/m2'.");
    try expectContains(launched.text, "subagents.watchdog.rules.roleModels.worker.deny matches 'acme/*'. worker must not use acme");
    try expectContains(launched.text, "echo:write the file");
    try std.testing.expectEqual(@as(usize, 1), warned_run.jobList().len);

    // An allowed model is untouched: no warning line at all.
    try fixture.write("agent/settings.json",
        \\{"subagents":{"watchdog":{"rules":{"action":"block","roleModels":{"worker":{"allow":["acme/m2"]}}}}}}
    );
    var allowed_run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer allowed_run.deinit();
    allowed_run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    cmds.installLaunchRules(a, fixture.cwd, fixture.agent_dir, &allowed_run);
    var allowed_ctx: plugin.Ctx = .{ .alloc = a, .subagents = &allowed_run };
    var clean = try subagents.executeSubagent(&allowed_ctx, denied.value);
    defer clean.deinit(a);
    try std.testing.expect(!clean.is_err);
    try std.testing.expectEqualStrings("echo:write the file", clean.text);

    // A background launch is checked the same way, and `bg_wait` only waits:
    // it starts nothing, so the rules have nothing to say about it.
    try rulesSettings(&fixture, "warn");
    var bg_run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer bg_run.deinit();
    bg_run.agent_dirs = .{ .cwd = fixture.cwd, .agent_dir = fixture.agent_dir };
    cmds.installLaunchRules(a, fixture.cwd, fixture.agent_dir, &bg_run);
    var bg_ctx: plugin.Ctx = .{ .alloc = a, .subagents = &bg_run };
    var bg_args = try std.json.parseFromSlice(std.json.Value, a, "{\"agent\":\"worker\",\"model\":\"acme/m2\",\"task\":\"write the file\",\"async\":true}", .{});
    defer bg_args.deinit();
    var bg = try subagents.executeSubagent(&bg_ctx, bg_args.value);
    defer bg.deinit(a);
    try std.testing.expect(!bg.is_err);
    try expectContains(bg.text, "Watchdog warning:");
    try std.testing.expectEqual(@as(usize, 1), bg_run.jobList().len);
    var wait_args = try std.json.parseFromSlice(std.json.Value, a, "{\"all\":true,\"timeoutMs\":20000}", .{});
    defer wait_args.deinit();
    var waited = try subagents.executeBgWait(&bg_ctx, wait_args.value);
    defer waited.deinit(a);
    try std.testing.expect(!waited.is_err);
    try std.testing.expect(std.mem.indexOf(u8, waited.text, "Watchdog warning") == null);
    try std.testing.expectEqual(@as(usize, 1), bg_run.jobList().len);
    try std.testing.expectEqual(@as(u64, 1), bg_run.spawnCount());
}

test "P20-C model resolution drops a trailing date stamp on either side, and only a plausible one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const registry = [_]prof.RegistryModel{
        .{ .provider = "acme", .id = "claude-haiku-4-5-20251001" },
        .{ .provider = "acme", .id = "plain-1" },
        .{ .provider = "acme", .id = "plain-2-2025-10-01" },
        .{ .provider = "acme", .id = "odd-3-20259999" },
    };
    // undated query -> dated entry, compact and dashed stamps, and the reverse.
    try std.testing.expectEqualStrings("acme/claude-haiku-4-5-20251001", try wds.resolveCandidate(a, "acme/claude-haiku-4-5", &registry, null));
    try std.testing.expectEqualStrings("acme/claude-haiku-4-5-20251001", try wds.resolveCandidate(a, "claude-haiku-4.5", &registry, null));
    try std.testing.expectEqualStrings("acme/plain-2-2025-10-01", try wds.resolveCandidate(a, "acme/plain-2", &registry, null));
    try std.testing.expectEqualStrings("acme/plain-1", try wds.resolveCandidate(a, "acme/plain-1-20250101", &registry, null));
    // the thinking suffix still rides along.
    try std.testing.expectEqualStrings("acme/claude-haiku-4-5-20251001:high", try wds.resolveCandidate(a, "acme/claude-haiku-4-5:high", &registry, null));
    // an implausible stamp (month 99) is not a date: no match, the query stays as given.
    try std.testing.expectEqualStrings("acme/odd-3", try wds.resolveCandidate(a, "acme/odd-3", &registry, null));
}

test "P20-C date-stamp resolution never crosses providers and is not guessed when ambiguous" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const registry = [_]prof.RegistryModel{
        .{ .provider = "acme", .id = "m-20250101" },
        .{ .provider = "other", .id = "m-20250202" },
    };
    // Ambiguous across providers without a preferred one: unchanged.
    try std.testing.expectEqualStrings("m", try wds.resolveCandidate(a, "m", &registry, null));
    // A preferred provider disambiguates.
    try std.testing.expectEqualStrings("other/m-20250202", try wds.resolveCandidate(a, "m", &registry, "other"));
    // A qualified query stays inside its provider.
    try std.testing.expectEqualStrings("acme/m-20250101", try wds.resolveCandidate(a, "acme/m", &registry, "other"));
}

const core = @import("../core.zig");
const watchdog_store = @import("subagent_watchdog_store.zig");
const p20d = @import("subagents_p20d_test.zig");
comptime {
    _ = p20d;
    _ = @import("child.zig");
}

test "P20-C the run's session events tell the watchdog what Pi's events do" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try fixture.write("agent/settings.json", "{\"subagents\":{\"watchdog\":{\"enabled\":true}}}");
    var fake = Fake{ .alloc = a };
    fake.steps = &.{.{ .warn = finding("Claims tests passed without running them", .high, .blocker) }};
    cmds.configure(fixture.cwd, fixture.agent_dir, null, false);
    const rt = try wd.Runtime.init(std.testing.allocator, fixture.agent_dir, fixture.cwd, fake.hooks());
    cmds.installWatchdog(rt);
    var inner = core.session.NullStore.init();
    var store = watchdog_store.Store.init(std.testing.allocator, &inner.session_store, fixture.cwd);
    defer store.session_store.deinit();

    // A prompt starts the run; the state of the repo is the baseline.
    try store.session_store.append("s", .{ .data = .{ .prompt = .{ .text = "fix the parser" } } });
    fake.key = "k1";
    // A turn that edits a file and asks for the tool's result, then a final
    // answer: the run ends there, and the boundary review runs once.
    try store.session_store.append("s", .{ .data = .{ .tool_call = .{ .id = "c1", .name = "edit", .args = "{\"path\":\"a.zig\",\"oldText\":\"x\",\"newText\":\"y\"}" } } });
    try store.session_store.append("s", .{ .data = .{ .tool_result = .{ .id = "c1", .output = "Edited a.zig", .details_json = "{\"diff\":\"-x\\n+y\"}" } } });
    try store.session_store.append("s", .{ .data = .{ .stop = .{ .reason = .tool } } });
    try std.testing.expectEqual(@as(usize, 0), fake.deltas.items.len);
    try store.session_store.append("s", .{ .data = .{ .text = .{ .text = "All done." } } });
    try store.session_store.append("s", .{ .data = .{ .stop = .{ .reason = .done } } });
    try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);
    const delta = fake.deltas.items[0];
    try expectContains(delta, "User prompt:\nfix the parser");
    try expectContains(delta, "Tool call: edit\nArguments:\n");
    // The edit's text is not copied into the delta, only its size.
    try expectContains(delta, "newText: [omitted 1 chars; use tool result diff]");
    try expectContains(delta, "Tool result: edit\nDiff:\n-x\n+y");
    try expectContains(delta, "Assistant:\nAll done.\nAssistant stop: stop");
    try std.testing.expectEqual(@as(usize, 1), fake.shown.items.len);
    try std.testing.expectEqualStrings("Claims tests passed without running them", fake.shown.items[0].warning.summary);
}

test "P20-C live watchdog delivery preserves flags, user visibility and callback failure" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    const Capture = struct {
        a: std.mem.Allocator,
        content: []const u8 = "",
        how: wd.Delivery = .{},
        count: usize = 0,
        fail: bool = false,
        fn send(raw: ?*anyopaque, content: []const u8, how: wd.Delivery) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail) return error.DeliberateWatchdogDeliveryFailure;
            self.content = try self.a.dupe(u8, content);
            self.how = how;
            self.count += 1;
        }
    };
    var capture: Capture = .{ .a = a };
    const previous = cmds.setWatchdogDeliverySink(.{ .context = &capture, .send_fn = Capture.send });
    defer _ = cmds.setWatchdogDeliverySink(previous);
    try std.testing.expect(cmds.takeWatchdogDeliveryError() == null);
    const rt = (try cmds.watchdogRuntime(fixture.ctx())).?;
    const warning = finding("A real missed constraint", .high, .blocker);
    const how: wd.Delivery = .{ .deliver_as = .steer, .trigger_turn = true };
    rt.hooks.display_warning.?(null, warning, how);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(.warning, capture.how.kind);
    try expectContains(capture.content, "<subagent_watchdog");
    try std.testing.expectEqual(wd.DeliverAs.steer, capture.how.deliver_as);
    try std.testing.expectEqual(@as(?bool, true), capture.how.trigger_turn);
    rt.hooks.display_user_warning.?(null, warning);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    rt.hooks.display_clarification.?(null, "Main watchdog clarification:\nWhich branch?");
    try std.testing.expectEqual(@as(usize, 2), capture.count);
    try std.testing.expectEqual(.clarification, capture.how.kind);
    try std.testing.expectEqual(wd.DeliverAs.steer, capture.how.deliver_as);
    try std.testing.expectEqual(@as(?bool, true), capture.how.trigger_turn);
    try std.testing.expectEqualStrings("Main watchdog clarification:\nWhich branch?", capture.content);
    capture.fail = true;
    rt.hooks.display_warning.?(null, warning, how);
    try std.testing.expectEqual(error.DeliberateWatchdogDeliveryFailure, cmds.takeWatchdogDeliveryError().?);
    try std.testing.expect(cmds.takeWatchdogDeliveryError() == null);
}

test "P20-C actual parent and child enforce the Job RPC custom read block list" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try e2e.Profile.init(alloc, &tmp);
    defer profile.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const hdr = [_][]const u8{ "Content-Type: text/event-stream", "Connection: close" };
    const resps = [_]http_mock.Response{
        .{ .status = "200 OK", .headers = &hdr, .body = try toolSse(a, "parent-call", "subagent", "{\"agent\":\"scout\",\"task\":\"Read first.txt and second.txt, then finish.\",\"model\":\"stub/stub-chat\",\"async\":false,\"toolBudget\":{\"hard\":1,\"block\":[\"read\"]}}") },
        .{ .status = "200 OK", .headers = &hdr, .body = try toolSse(a, "first", "read", "{\"path\":\"first.txt\"}") },
        .{ .status = "200 OK", .headers = &hdr, .body = try toolSse(a, "second", "read", "{\"path\":\"second.txt\"}") },
        .{ .status = "200 OK", .headers = &hdr, .body = try chatSse(a, "Child finished.") },
        .{ .status = "200 OK", .headers = &hdr, .body = try chatSse(a, "Parent finished.") },
    };
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const url = try server.urlAlloc(a, "/v1");
    const models = try std.fmt.allocPrint(
        a,
        "{{\"providers\":{{\"stub\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{{\"id\":\"stub-chat\"}}]}}}}}}",
        .{url},
    );
    try profile.writeModels(models);
    try iog.makePath(tmp.dir, "home/.pi/agent/npm/node_modules/pi-subagents");
    try iog.writeFile(tmp.dir, "home/.pi/agent/npm/node_modules/pi-subagents/package.json", "{\"name\":\"pi-subagents\",\"version\":\"0.73.1\",\"pi\":{\"extensions\":[\"./index.js\"]}}");
    try iog.writeFile(tmp.dir, "home/.pi/agent/npm/node_modules/pi-subagents/index.js", "// package identity fixture");
    try profile.writeSettings("{\"packages\":[\"npm:pi-subagents@0.73.1\"]}");
    try iog.makePath(tmp.dir, "cwd/.agents");
    try iog.writeFile(tmp.dir, "cwd/.agents/scout.md", "Read the requested files and summarize.");
    try iog.writeFile(tmp.dir, "cwd/first.txt", "FIRST-FILE-CONTENT");
    try iog.writeFile(tmp.dir, "cwd/second.txt", "SECOND-FILE-MUST-STAY-UNREAD");
    const thread = try server.spawn();
    var result = try profile.run(&.{ "--mode", "json", "--model", "stub/stub-chat", "--tools", "subagent", "--no-session", "--prompt", "Delegate one bounded read task." });
    defer result.deinit(alloc);
    try server.join(thread);
    if (result.code != 0 or server.requestCount() != 5) {
        std.debug.print("P20 parent/child budget: code={d} requests={d}\nstdout={s}\nstderr={s}\n", .{ result.code, server.requestCount(), result.stdout, result.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expectEqual(@as(usize, 5), server.requestCount());
    try expectContains(server.request(2), "FIRST-FILE-CONTENT");
    try expectContains(server.request(3), "Tool budget hard limit reached after 2 tool calls (hard 1). The 'read' tool is blocked");
    try std.testing.expect(std.mem.indexOf(u8, server.request(3), "SECOND-FILE-MUST-STAY-UNREAD") == null);
    try expectContains(server.request(4), "Child finished.");
}

test "P20-NOTIFY actual JSON run: an async child's answer reaches the parent as a subagent-notify message" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try e2e.Profile.init(alloc, &tmp);
    defer profile.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const hdr = [_][]const u8{ "Content-Type: text/event-stream", "Connection: close" };
    // The parent calls `subagent` without `async` (the default is async), then
    // ends its turn. The parent's second request and the child's only one race
    // for the next two responses, so both get the same answer. The run waits
    // for the child (`Run.settle`), and the child's notice starts the parent's
    // last request.
    const resps = [_]http_mock.Response{
        .{ .status = "200 OK", .headers = &hdr, .body = try toolSse(a, "parent-call", "subagent", "{\"agent\":\"scout\",\"task\":\"Answer ACK.\",\"model\":\"stub/stub-chat\"}") },
        .{ .status = "200 OK", .headers = &hdr, .body = try chatSse(a, "ACK-FROM-STUB") },
        .{ .status = "200 OK", .headers = &hdr, .body = try chatSse(a, "ACK-FROM-STUB") },
        .{ .status = "200 OK", .headers = &hdr, .body = try chatSse(a, "Parent read the result.") },
    };
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const url = try server.urlAlloc(a, "/v1");
    const models = try std.fmt.allocPrint(
        a,
        "{{\"providers\":{{\"stub\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{{\"id\":\"stub-chat\"}}]}}}}}}",
        .{url},
    );
    try profile.writeModels(models);
    try iog.makePath(tmp.dir, "home/.pi/agent/npm/node_modules/pi-subagents");
    try iog.writeFile(tmp.dir, "home/.pi/agent/npm/node_modules/pi-subagents/package.json", "{\"name\":\"pi-subagents\",\"version\":\"0.73.1\",\"pi\":{\"extensions\":[\"./index.js\"]}}");
    try iog.writeFile(tmp.dir, "home/.pi/agent/npm/node_modules/pi-subagents/index.js", "// package identity fixture");
    try profile.writeSettings("{\"packages\":[\"npm:pi-subagents@0.73.1\"]}");
    try iog.makePath(tmp.dir, "cwd/.agents");
    try iog.writeFile(tmp.dir, "cwd/.agents/scout.md", "Answer the task.");
    const thread = try server.spawn();
    var result = try profile.run(&.{ "--mode", "json", "--model", "stub/stub-chat", "--tools", "subagent", "--no-session", "--prompt", "Delegate one task." });
    defer result.deinit(alloc);
    try server.join(thread);
    if (result.code != 0 or server.requestCount() != 4) {
        std.debug.print("P20-NOTIFY json run: code={d} requests={d}\nstdout={s}\nstderr={s}\n", .{ result.code, server.requestCount(), result.stdout, result.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    // The tool answered with the receipt, not the child's answer. The
    // parent's second request is the second or the third one the hub saw.
    const receipt = "Async: scout [subagent-1]";
    try std.testing.expect(std.mem.indexOf(u8, server.request(1), receipt) != null or std.mem.indexOf(u8, server.request(2), receipt) != null);
    // The parent's last request carries the notice, built from the child's answer.
    try expectContains(server.request(3), "Background task completed: **scout** (subagent-1)");
    try expectContains(server.request(3), "ACK-FROM-STUB");
    try expectContains(server.request(3), "Parent action: Read the saved results above");
    // The JSON event stream shows it as a custom message of the package's type.
    try expectContains(result.stdout, "\"customType\":\"subagent-notify\"");
    try expectContains(result.stdout, "Parent read the result.");
}

test "P20-C nested watchdog text sinks restore the outer run's callback" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Capture = struct {
        var outer_count: usize = 0;
        var inner_count: usize = 0;
        fn outer(_: []const u8) void {
            outer_count += 1;
        }
        fn inner(_: []const u8) void {
            inner_count += 1;
        }
    };
    Capture.outer_count = 0;
    Capture.inner_count = 0;
    const previous = cmds.swapWatchdogSink(Capture.outer);
    defer _ = cmds.swapWatchdogSink(previous);
    const rt = (try cmds.watchdogRuntime(fixture.ctx())).?;
    const warning = finding("A warning before and after a nested run", .medium, .concern);
    rt.hooks.display_user_warning.?(null, warning);
    const outer = cmds.swapWatchdogSink(Capture.inner);
    rt.hooks.display_user_warning.?(null, warning);
    _ = cmds.swapWatchdogSink(outer);
    rt.hooks.display_user_warning.?(null, warning);
    try std.testing.expectEqual(@as(usize, 2), Capture.outer_count);
    try std.testing.expectEqual(@as(usize, 1), Capture.inner_count);
}

test "P20-C catalog aliases keep unregistered owners and registered provider separators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const registry = [_]prof.RegistryModel{
        .{ .provider = "acme", .id = "owner/alpha-20251001" },
        .{ .provider = "acme", .id = "beta-20251001" },
        .{ .provider = "other", .id = "beta-20250101" },
        .{ .provider = "openrouter", .id = "openrouter/auto-beta" },
    };
    try std.testing.expectEqualStrings("acme/owner/alpha-20251001", try wds.resolveCandidate(a, "owner/alpha", &registry, null));
    try std.testing.expectEqualStrings("acme/beta-20251001", try wds.resolveCandidate(a, "ACME.beta", &registry, "other"));
    try std.testing.expectEqualStrings("other/beta-20250101", try wds.resolveCandidate(a, "other:beta", &registry, "acme"));
    try std.testing.expectEqualStrings("openrouter/openrouter/auto-beta", try wds.resolveCandidate(a, "openrouter/auto-beta", &registry, null));
}

// ---------------------------------------------------------------------------
// §6 R-07: one child watchdog per launched child
// (`register-child.js`, `child-status.js`, `runtime.js:701-756`, `review.js`)
// ---------------------------------------------------------------------------

/// The watchdog settings a child needs: the watchdog on, the children's switch
/// on, and clarification allowed (`resolveChildWatchdogConfig`,
/// `child-status.js:6-30`; `clarification`, `settings.js`).
fn childWatchdogSettings(fixture: *Fixture) !void {
    try fixture.write("agent/settings.json", "{\"subagents\":{\"watchdog\":{\"enabled\":true,\"clarification\":true,\"children\":{\"enabled\":true}}}}");
}

test "P20-C child watchdog: a launched child that changed a file records one finding on its own runtime" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try childWatchdogSettings(&fixture);
    var fake = Fake{ .alloc = a };
    // The child finds the repo at its launch (`session_start`,
    // `register-child.js:74-82`) and leaves a file changed at its boundary: the
    // review is gated on a changed repo (`reviewChangesOnly`, `:56`).
    fake.key_script = &.{ "launch", "launch", "changed" };
    fake.steps = &.{.{ .warn = finding("Claims tests passed without running them", .high, .blocker) }};
    const previous_hooks = cmds.setChildWatchdogHooks(fake.hooks());
    defer _ = cmds.setChildWatchdogHooks(previous_hooks);

    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    cmds.installChildWatchdog(a, fixture.cwd, fixture.agent_dir, &run);
    const outcome = try run.runForeground(.{ .agent = "worker", .task = "work" }, null);
    defer {
        run.alloc.free(outcome.text);
        run.alloc.free(outcome.output);
        if (outcome.err_msg) |message| run.alloc.free(message);
        if (outcome.saved_output_path) |path| run.alloc.free(path);
        if (outcome.output_reference) |message| run.alloc.free(message);
        if (outcome.output_error) |message| run.alloc.free(message);
    }
    try std.testing.expectEqual(subagents.JobState.done, outcome.state);
    try std.testing.expectEqual(@as(usize, 1), run.jobList().len);
    const job = run.jobList()[0];

    // One `ChildRuntime` per launched child (`child-status.js`), with the one
    // finding its boundary review raised, and the child's feed was the delta
    // (`register-child.js:104-114`).
    const child = cmds.childWatchdogOf(job).?;
    var snap = try child.child.snapshot(a);
    defer snap.deinit(a);
    try std.testing.expectEqual(wd.ChildStatus.reviewing_or_warned, snap.status);
    try std.testing.expectEqual(@as(usize, 1), snap.findings.len);
    try std.testing.expectEqualStrings("test-gap", snap.findings[0].category);
    try std.testing.expectEqualStrings("The log shows no test command.", snap.findings[0].evidence);
    try std.testing.expectEqual(@as(usize, 1), fake.deltas.items.len);
    try expectContains(fake.deltas.items[0], "echo:work");
    try expectContains(fake.deltas.items[0], "Changed repo paths:\n- a.zig");

    // `/subagents-watchdog status` counts the finding per child.
    var ctx = try watchdogCtx(&fixture);
    ctx.run = &run;
    const status = (try cmds.execute(ctx, .subagents_watchdog, "status")).text;
    try expectContains(status, "\n\nChild watchdogs: 1 (1 finding)\n- subagent-1 (worker): reviewing · 1 finding");
}

test "P20-C child watchdog: a child that stops before the boundary leaves its runtime idle" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try childWatchdogSettings(&fixture);
    var fake = Fake{ .alloc = a };
    // The repo looks the same at the boundary as at the launch, so the child's
    // watchdog has nothing to review and its status stays `idle`
    // (`handleAgentEnd` clears the buffered delta, `runtime.js:312-400`).
    fake.key_script = &.{ "launch", "launch", "launch", "launch" };
    fake.steps = &.{.{ .clean = {} }};
    const previous_hooks = cmds.setChildWatchdogHooks(fake.hooks());
    defer _ = cmds.setChildWatchdogHooks(previous_hooks);

    var harness: cmds.Harness = .{ .mode = .silent };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    cmds.installChildWatchdog(a, fixture.cwd, fixture.agent_dir, &run);
    const id = try run.spawnBackground(.{ .agent = "worker", .task = "work" });
    try run.stop(id);
    const waited = try run.wait(id, 20_000, null);
    try std.testing.expectEqual(subagents.JobState.canceled, waited.state);
    const child = cmds.childWatchdogOf(run.jobList()[0]).?;
    try std.testing.expectEqual(wd.ChildStatus.idle, try child.child.status());
    var snap = try child.child.snapshot(a);
    defer snap.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), snap.findings.len);
    // Nothing was reviewed: the boundary found no change.
    try std.testing.expectEqual(@as(usize, 0), fake.deltas.items.len);
}

test "P20-C child watchdog: a child's clarification reaches the parent's transcript once" {
    defer cmds.clear();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = fixture.alloc();
    try childWatchdogSettings(&fixture);
    var fake = Fake{ .alloc = a };
    fake.key_script = &.{ "launch", "launch", "changed" };
    fake.steps = &.{.{ .clarify = .{ .question = "Which branch should the child have read?", .evidence = "The child's feed names two branches." } }};
    const previous_hooks = cmds.setChildWatchdogHooks(fake.hooks());
    defer _ = cmds.setChildWatchdogHooks(previous_hooks);
    const Capture = struct {
        a: std.mem.Allocator,
        content: []const u8 = "",
        how: wd.Delivery = .{},
        count: usize = 0,
        fn send(raw: ?*anyopaque, content: []const u8, how: wd.Delivery) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.content = try self.a.dupe(u8, content);
            self.how = how;
            self.count += 1;
        }
    };
    var capture: Capture = .{ .a = a };
    const previous_sink = cmds.setWatchdogDeliverySink(.{ .context = &capture, .send_fn = Capture.send });
    defer _ = cmds.setWatchdogDeliverySink(previous_sink);

    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(a, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    cmds.installChildWatchdog(a, fixture.cwd, fixture.agent_dir, &run);
    const outcome = try run.runForeground(.{ .agent = "worker", .task = "work" }, null);
    defer {
        run.alloc.free(outcome.text);
        run.alloc.free(outcome.output);
        if (outcome.err_msg) |message| run.alloc.free(message);
        if (outcome.saved_output_path) |path| run.alloc.free(path);
        if (outcome.output_reference) |message| run.alloc.free(message);
        if (outcome.output_error) |message| run.alloc.free(message);
    }
    // One child-origin clarification, in the package's words for the missing
    // orchestrator context (`review.js`'s `watchdog_ask` tail), delivered the
    // way a clarification is (`deliverAs: "steer"`, `triggerTurn: true`,
    // `register-main.js:399`).
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(.clarification, capture.how.kind);
    try std.testing.expectEqual(wd.Delivery.Origin.child, capture.how.origin);
    try std.testing.expectEqual(wd.DeliverAs.steer, capture.how.deliver_as);
    try std.testing.expectEqual(@as(?bool, true), capture.how.trigger_turn);
    try expectContains(capture.content, "Child watchdog clarification:\nWhich branch should the child have read?\nEvidence: The child's feed names two branches.");
    try std.testing.expect(run.jobList()[0].child_watchdog != null);
    try std.testing.expect(cmds.takeWatchdogDeliveryError() == null);
}
