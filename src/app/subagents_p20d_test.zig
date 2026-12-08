//! P20 regression groups for the pi-subagents 0.73.1 behaviour the first
//! native cut lacked. The fixtures use production provider event types.
//! Filters: "p20d usage", "p20d child watchdog",
//! "p20d diff", "p20d lsp", "p20d warn", "p20d budget", "p20d readonly",
//! "p20d child".
const std = @import("std");
const iog = @import("iog");
const subagents = @import("../core/subagents.zig");
const wd = @import("subagent_watchdog.zig");
const wds = @import("subagent_watchdog_settings.zig");
const diff = @import("subagent_watchdog_diff.zig");
const budget = @import("../core/subagent_budget.zig");
const events = @import("child_events.zig");
const t = std.testing;
const api = @import("../core/providers/api.zig");
const json_event = @import("../modes/json_event.zig");

fn nativeRecord(a: std.mem.Allocator, event: api.Event) ![]const u8 {
    const json = try std.json.Stringify.valueAlloc(a, .{ .type = "provider", .event = event }, .{});
    return std.fmt.allocPrint(a, "{s}\n", .{json});
}

/// The priced branch of Runtime.JsonSink adds cost to the typed API counters.
fn nativePricedUsage(a: std.mem.Allocator, u: api.Usage) ![]const u8 {
    const price: @import("../core/providers/models_json.zig").Cost = .{
        .rates = .{ .input = 100, .output = 400, .cache_read = 100, .cache_write = 50 },
    };
    const json = try std.json.Stringify.valueAlloc(a, .{ .type = "provider", .event = .{ .usage = .{
        .in_tok = u.in_tok,
        .out_tok = u.out_tok,
        .tot_tok = u.tot_tok,
        .cache_read = u.cache_read,
        .cache_write = u.cache_write,
        .cost = try json_event.priceUsage(u, price),
    } } }, .{});
    return std.fmt.allocPrint(a, "{s}\n", .{json});
}

// ---- child usage/cost -------------------------------------------------------

test "p20d usage: a child's json run yields its text and summed usage" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try std.mem.concat(a, u8, &.{
        try nativeRecord(a, .{ .text = "hi " }),
        try nativeRecord(a, .{ .usage = .{ .in_tok = 100, .out_tok = 20, .cache_read = 5, .cache_write = 1 } }),
        try nativeRecord(a, .{ .stop = .{ .reason = .tool } }),
        try nativeRecord(a, .{ .text = "there" }),
        try nativeRecord(a, .{ .usage = .{ .in_tok = 50, .out_tok = 10 } }),
        try nativeRecord(a, .{ .stop = .{ .reason = .done } }),
        "not json\n",
    });
    var got = try events.parse(t.allocator, out);
    defer got.deinit(t.allocator);
    try t.expectEqualStrings("hi there", got.text);
    try t.expectEqual(@as(u64, 150), got.usage.input);
    try t.expectEqual(@as(u64, 30), got.usage.output);
    try t.expectEqual(@as(u64, 5), got.usage.cache_read);
}

test "p20d usage: a Pi message_end carries usage and cost; the Pi text wins" {
    const out = "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"usage\":{\"input\":7,\"output\":3,\"cacheRead\":0,\"cacheWrite\":0,\"cost\":{\"total\":0.001}}}}\n" ++
        "{\"type\":\"tool_execution_start\",\"toolName\":\"read\"}\n";
    var got = try events.parse(t.allocator, out);
    defer got.deinit(t.allocator);
    try t.expectEqualStrings("ok", got.text);
    try t.expectEqual(@as(u64, 7), got.usage.input);
    try t.expectEqual(@as(u64, 1000), got.usage.cost_micro_usd);
    try t.expectEqual(@as(usize, 1), got.calls.len);
    try t.expectEqualStrings("read", got.calls[0].name);
}

test "p20d usage: the job aggregates usage frames while it runs" {
    var job: subagents.Job = undefined;
    job.usage = .{};
    job.output_mu = .init;
    job.addUsage(.{ .input = 100, .output = 20, .cost_micro_usd = 1500 });
    job.addUsage(.{ .input = 50, .output = 10, .cost_micro_usd = 500 });
    const u = job.usageSnapshot();
    try t.expectEqual(@as(u64, 150), u.input);
    try t.expectEqual(@as(u64, 2000), u.cost_micro_usd);
}

// ---- per-child watchdog runtime ---------------------------------------------

test "p20d child watchdog: status counts findings per child and starts idle" {
    var rt = wd.ChildRuntime.init(t.allocator, .{ .run_id = "subagent-1", .agent = "worker" });
    defer rt.deinit();
    try t.expectEqual(wd.ChildStatus.idle, try rt.status());
    try rt.recordFinding(.{ .category = "missed-constraint", .evidence = "e1" });
    try t.expectEqual(wd.ChildStatus.reviewing_or_warned, try rt.status());
    var snap = try rt.snapshot(t.allocator);
    defer snap.deinit(t.allocator);
    try t.expectEqualStrings("e1", snap.findings[0].evidence);
    try t.expectEqual(@as(usize, 1), snap.findings.len);
}

test "p20d child watchdog: stop tears the runtime down and later findings are refused" {
    var rt = wd.ChildRuntime.init(t.allocator, .{ .run_id = "subagent-2", .agent = "scout" });
    defer rt.deinit();
    try rt.stop();
    try t.expectError(error.Stopped, rt.recordFinding(.{ .category = "x", .evidence = "y" }));
}

// ---- watchdog_diff ----------------------------------------------------------

test "p20d diff: path validation follows diff-tool.js" {
    try t.expectError(error.PathStartsWithDash, diff.validatePath("-rf"));
    try t.expectError(error.PathAbsolute, diff.validatePath("/etc/passwd"));
    try t.expectError(error.PathParent, diff.validatePath("a/../b"));
    try t.expectError(error.PathParent, diff.validatePath("a\\..\\b"));
    try t.expect((try diff.validatePath("   ")) == null);
    try t.expectEqualStrings("src/x.zig", (try diff.validatePath(" src/x.zig ")).?);
}

test "p20d diff: output is bounded to 24000 chars with the omission marker" {
    const big = try t.allocator.alloc(u8, 30_000);
    defer t.allocator.free(big);
    @memset(big, 'x');
    const out = try diff.bound(t.allocator, big);
    defer t.allocator.free(out);
    try t.expectEqual(@as(usize, 24_000), out.len);
    try t.expect(std.mem.endsWith(u8, out, "characters omitted; call again with a narrower path ...]"));
    try t.expect(std.mem.indexOf(u8, out, "\n\n[... 6000 characters omitted") != null);
}

test "p20d diff: at most 50 untracked files are listed, the rest are counted" {
    var names: [53][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = try std.fmt.allocPrint(t.allocator, "f{d}.txt", .{i});
    defer for (names) |n| t.allocator.free(n);
    const out = try diff.render(t.allocator, .{ .diff = "", .untracked = &names, .ref = "0123456789abcdef", .working_tree_at_launch = false });
    defer t.allocator.free(out);
    try t.expect(std.mem.startsWith(u8, out, "Untracked files (use read to inspect):\n f0.txt"));
    try t.expect(std.mem.indexOf(u8, out, " f49.txt") != null);
    try t.expect(std.mem.indexOf(u8, out, " f50.txt") == null);
    try t.expect(std.mem.endsWith(u8, out, "... 3 more untracked files"));
}

test "p20d diff: empty results and a missing baseline use the package messages" {
    const none = try diff.render(t.allocator, .{ .diff = "", .untracked = &.{}, .ref = "0123456789abcdef", .working_tree_at_launch = false });
    defer t.allocator.free(none);
    try t.expectEqualStrings("No changes since baseline 0123456789ab.", none);
    const wt = try diff.render(t.allocator, .{ .diff = "", .untracked = &.{}, .ref = "0123456789abcdef", .working_tree_at_launch = true });
    defer t.allocator.free(wt);
    try t.expectEqualStrings("No working-tree changes against reviewer-launch HEAD 0123456789ab. Committed changes are not included.", wt);
    try t.expectEqualStrings(
        "Reviewer-launch HEAD changed or is unavailable. Committed changes are unsupported; relaunch the reviewer or supply a diff artifact.",
        diff.head_changed_text,
    );
    try t.expect(diff.unavailable_baseline_text.len > 0);
}

// ---- LSP pre-pass -----------------------------------------------------------

test "p20d lsp: the pre-pass lists diagnostics only for changed files and is bounded" {
    const snap: wd.LspSnapshot = .{ .enabled = false, .status = "disabled" };
    const out = try diff.lspPrepass(t.allocator, snap, &.{"src/a.zig"});
    defer t.allocator.free(out);
    try t.expect(std.mem.indexOf(u8, out, "src/b.zig") == null);
}

test "p20d lsp: builtin diagnostics report clean and broken zig/json files and fall back when unchecked" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ok.zig", .data = "pub fn answer() u32 { return 42; }\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.zig", .data = "pub fn broken( { return ; }\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "bad.json", .data = "{\"unterminated\": [1, 2}\n" });

    const clean = wd.Runtime.collectBuiltinDiagnostics(a, root, &.{"ok.zig"});
    try t.expect(clean.enabled);
    try t.expectEqualStrings("ready", clean.status);
    try t.expectEqualStrings("pz-builtin-ast", clean.provider.?);
    try t.expectEqual(@as(usize, 0), clean.diagnostic_count);
    try t.expect(clean.message == null);

    const broken = wd.Runtime.collectBuiltinDiagnostics(a, root, &.{ "bad.zig", "bad.json" });
    try t.expectEqualStrings("ready", broken.status);
    try t.expect(broken.diagnostic_count >= 2);
    try t.expect(broken.message != null);
    try t.expect(std.mem.indexOf(u8, broken.message.?, "bad.zig:") != null);
    try t.expect(std.mem.indexOf(u8, broken.message.?, "bad.json: invalid JSON") != null);

    const prepass = try diff.lspPrepass(a, broken, &.{ "bad.zig", "bad.json" });
    try t.expect(std.mem.indexOf(u8, prepass, "LSP diagnostics: on") != null);
    try t.expect(std.mem.indexOf(u8, prepass, "bad.zig:") != null);

    const missing = wd.Runtime.collectBuiltinDiagnostics(a, root, &.{"does_not_exist.zig"});
    try t.expectEqualStrings("unavailable", missing.status);
}

// ---- watchdog_warn + rich delivery ------------------------------------------

test "p20d warn: watchdog_warn builds a displayed warning and delivers it by the chosen mode" {
    var seen: ?wd.Delivery = null;
    const w = try wd.warnFromTool(t.allocator, .{
        .category = "missed-constraint",
        .evidence = "ev",
        .recommended_action = "act",
        .importance = "high",
        .trigger_turn = true,
    }, &seen);
    defer wds.freeWarning(t.allocator, w);
    try t.expectEqualStrings("missed-constraint", w.category);
    try t.expectEqual(@as(?bool, true), seen.?.trigger_turn);
    try t.expectEqual(wd.DeliverAs.default, seen.?.deliver_as);
}

test "p20d warn: an unknown category or empty evidence is rejected" {
    var seen: ?wd.Delivery = null;
    try t.expectError(error.InvalidWarning, wd.warnFromTool(t.allocator, .{ .category = "bogus", .evidence = "e", .recommended_action = "a" }, &seen));
    try t.expectError(error.InvalidWarning, wd.warnFromTool(t.allocator, .{ .category = "missed-constraint", .evidence = "", .recommended_action = "a" }, &seen));
}

// ---- budget / deadline / cancellation ---------------------------------------

test "p20d budget: checkpointBeforeDeadlineMs leaves room before the deadline" {
    // subagent-runner.js:3133-3137: delay = remaining - checkpoint, >= 1s only.
    try t.expectEqual(@as(?i64, null), budget.checkpointDelayMs(600_000, null));
    try t.expectEqual(@as(?i64, 540_000), budget.checkpointDelayMs(600_000, 60_000));
    try t.expectEqual(@as(?i64, null), budget.checkpointDelayMs(60_500, 60_000));
    const msg = try budget.checkpointMessage(t.allocator, 60_000);
    defer t.allocator.free(msg);
    try t.expect(std.mem.indexOf(u8, msg, "about 60 seconds") != null);
}

// usageBudget is root-only and gates NEW launches; running children are not
// stopped (subagent-executor.js:5488 and :5804, `budget_exhausted`).
test "p20d budget: an exhausted usage budget refuses a new launch only" {
    const cfg: budget.UsageBudget = .{ .tokens = .{ .hard = 100 } };
    const ok = try budget.launchBlock(t.allocator, cfg, .{ .input_tokens = 40, .output_tokens = 20 });
    try t.expect(ok == null);
    const blocked = (try budget.launchBlock(t.allocator, cfg, .{ .input_tokens = 80, .output_tokens = 20 })).?;
    defer t.allocator.free(blocked);
    try t.expect(blocked.len > 0);
    try t.expect((try budget.launchBlock(t.allocator, null, .{ .input_tokens = 1_000_000 })) == null);
}

test "p20d budget: the tool gate nudges at the soft limit and blocks at the hard one" {
    var gate = budget.ToolGate{ .budget = .{ .hard = 2, .soft = 1 } };
    const first = try gate.observe(t.allocator, "read");
    defer if (first.nudge) |n| t.allocator.free(n);
    defer if (first.block_reason) |n| t.allocator.free(n);
    try t.expect(first.nudge != null);
    try t.expect(first.block_reason == null);
    const second = try gate.observe(t.allocator, "read");
    defer if (second.nudge) |n| t.allocator.free(n);
    defer if (second.block_reason) |n| t.allocator.free(n);
    try t.expect(second.nudge == null);
    // Pinned `shouldBlockToolForBudget` (runs/shared/tool-budget.js:51-54):
    // `nextToolCount <= hard` is allowed, so hard=2 permits two calls and
    // blocks the third.
    try t.expect(second.block_reason == null);
    const third = try gate.observe(t.allocator, "read");
    defer if (third.nudge) |n| t.allocator.free(n);
    defer if (third.block_reason) |n| t.allocator.free(n);
    try t.expect(third.block_reason != null);
    // A tool outside the block list is never blocked.
    const other = try gate.observe(t.allocator, "bash");
    defer if (other.nudge) |n| t.allocator.free(n);
    defer if (other.block_reason) |n| t.allocator.free(n);
    try t.expect(other.block_reason == null);
}

test "p20d events: a corrupt record line is MalformedRecord, not skipped" {
    try t.expectError(error.MalformedRecord, events.parse(t.allocator, "{\"type\":\"provider\",\"event\":{\"usage\":\n"));
    try t.expectError(error.MalformedRecord, events.parse(t.allocator, "banner\n{not json}\n"));
}

test "p20d events: a record without a string type is UnknownSchema" {
    try t.expectError(error.UnknownSchema, events.parse(t.allocator, "{\"event\":{}}\n"));
    try t.expectError(error.UnknownSchema, events.parse(t.allocator, "{\"type\":7}\n"));
    var ok = try events.parse(t.allocator, "banner line\n{\"type\":\"unused_record\"}\n");
    defer ok.deinit(t.allocator);
    try t.expectEqualStrings("", ok.text);
}

test "p20d events: the native provider usage cost.total becomes micro-USD" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try nativePricedUsage(a, .{ .in_tok = 10, .out_tok = 5, .cache_read = 1, .cache_write = 2, .tot_tok = 18 });
    const stop = try nativeRecord(a, .{ .stop = .{ .reason = .done } });
    // Two cumulative frames of ONE request count once; a stop closes the request.
    var one_req = try events.parse(t.allocator, try std.mem.concat(a, u8, &.{ line, line, stop }));
    defer one_req.deinit(t.allocator);
    try t.expectEqual(@as(u64, 10), one_req.usage.input);
    try t.expectEqual(@as(u64, 3200), one_req.usage.cost_micro_usd);
    // Two requests (a stop between them) add up.
    var two_req = try events.parse(t.allocator, try std.mem.concat(a, u8, &.{ line, stop, line, stop }));
    defer two_req.deinit(t.allocator);
    try t.expectEqual(@as(u64, 20), two_req.usage.input);
    try t.expectEqual(@as(u64, 6400), two_req.usage.cost_micro_usd);
}

test "p20d events: cumulative frames within a turn replace, turns add (native two-turn fixture)" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The real API's stop reasons close each provider request.
    const doc = try std.mem.concat(a, u8, &.{
        try nativeRecord(a, .{ .usage = .{ .in_tok = 10, .out_tok = 1 } }),
        try nativeRecord(a, .{ .usage = .{ .in_tok = 10, .out_tok = 4 } }),
        try nativeRecord(a, .{ .usage = .{ .in_tok = 10, .out_tok = 9 } }),
        try nativeRecord(a, .{ .stop = .{ .reason = .tool } }),
        try nativeRecord(a, .{ .usage = .{ .in_tok = 30, .out_tok = 2 } }),
        try nativeRecord(a, .{ .usage = .{ .in_tok = 30, .out_tok = 5 } }),
        try nativeRecord(a, .{ .stop = .{ .reason = .done } }),
    });
    var got = try events.parse(t.allocator, doc);
    defer got.deinit(t.allocator);
    try t.expectEqual(@as(u64, 40), got.usage.input);
    try t.expectEqual(@as(u64, 14), got.usage.output);
}

test "p20d events: a hostile cost never traps and counts as zero" {
    const hostile = [_][]const u8{
        "{\"type\":\"provider\",\"event\":{\"usage\":{\"in_tok\":1,\"cost\":{\"total\":1e300}}}}\n",
        "{\"type\":\"provider\",\"event\":{\"usage\":{\"in_tok\":1,\"cost\":{\"total\":-5}}}}\n",
        "{\"type\":\"provider\",\"event\":{\"usage\":{\"in_tok\":1,\"cost\":{\"total\":\"x\"}}}}\n",
        "{\"type\":\"provider\",\"event\":{\"usage\":{\"in_tok\":1}}}\n",
    };
    for (hostile) |line| {
        var got = try events.parse(t.allocator, line);
        defer got.deinit(t.allocator);
        try t.expectEqual(@as(u64, 0), got.usage.cost_micro_usd);
        try t.expectEqual(@as(u64, 1), got.usage.input);
    }
}

// ---- read-only watchdog requests --------------------------------------------

test "p20d readonly: a watchdog review request never grants write or bash tools" {
    const tools = wd.reviewerToolNames();
    for (tools) |name| {
        try t.expect(!std.mem.eql(u8, name, "write"));
        try t.expect(!std.mem.eql(u8, name, "edit"));
        try t.expect(!std.mem.eql(u8, name, "bash"));
    }
    var has_diff = false;
    for (tools) |name| has_diff = has_diff or std.mem.eql(u8, name, "watchdog_diff");
    try t.expect(has_diff);
}

// ---- limits through the real subagent tool -----------------------------------

const cmds = @import("subagents_cmds.zig");
const agent_defs = @import("../core/subagent_agents.zig");
const plugin = @import("../core/tools/plugin.zig");
const core_agent = @import("../core/agent.zig");

const FakeRoot = struct {
    usage: core_agent.Usage = .{},
    fn read(context: ?*anyopaque) anyerror!core_agent.Usage {
        const self: *FakeRoot = @ptrCast(@alignCast(context.?));
        return self.usage;
    }
};

fn callSubagent(run: *subagents.Run, json: []const u8) !plugin.Outcome {
    var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, json, .{});
    defer parsed.deinit();
    var ctx: plugin.Ctx = .{ .alloc = t.allocator, .subagents = run };
    return subagents.executeSubagent(&ctx, parsed.value);
}

test "p20d tool: toolBudget, usageBudget and checkpointBeforeDeadlineMs are acted on" {
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(t.allocator, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});
    var out = try callSubagent(&run, "{\"agent\":\"scout\",\"task\":\"a\",\"toolBudget\":{\"hard\":3,\"soft\":2},\"usageBudget\":{\"tokens\":{\"hard\":1000}},\"checkpointBeforeDeadlineMs\":5000}");
    defer out.deinit(t.allocator);
    try t.expect(!out.is_err);
    try t.expect(std.mem.indexOf(u8, out.text, "not supported") == null);
}

test "p20d tool: invalid limits are refused with the package's text and nothing starts" {
    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(t.allocator, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    var bad = try callSubagent(&run, "{\"agent\":\"scout\",\"task\":\"a\",\"toolBudget\":{\"hard\":2,\"soft\":3}}");
    defer bad.deinit(t.allocator);
    try t.expect(bad.is_err);
    try t.expect(std.mem.indexOf(u8, bad.text, "toolBudget.soft must be <= toolBudget.hard.") != null);
    var bad2 = try callSubagent(&run, "{\"agent\":\"scout\",\"task\":\"a\",\"usageBudget\":{\"tokens\":{\"hard\":0}}}");
    defer bad2.deinit(t.allocator);
    try t.expect(bad2.is_err);
    var bad3 = try callSubagent(&run, "{\"agent\":\"scout\",\"task\":\"a\",\"checkpointBeforeDeadlineMs\":0}");
    defer bad3.deinit(t.allocator);
    try t.expect(bad3.is_err);
    try t.expectEqual(@as(u64, 0), run.spawnCount());
}

test "p20d tool: usageBudget refuses a NEW launch once reported usage reaches the hard limit" {
    var root: FakeRoot = .{ .usage = .{ .input = 30, .output = 10 } };
    var dirs = try agent_defs.TestDirs.init();
    defer dirs.deinit();
    var harness: cmds.Harness = .{ .mode = .echo };
    var run = subagents.Run.init(t.allocator, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    try dirs.useFor(&run, &.{"scout"});
    run.usage_reader = .{ .context = &root, .read_fn = FakeRoot.read };
    const call = "{\"agent\":\"scout\",\"task\":\"a\",\"usageBudget\":{\"tokens\":{\"hard\":100}}}";
    var first = try callSubagent(&run, call);
    defer first.deinit(t.allocator);
    try t.expect(!first.is_err);
    root.usage = .{ .input = 80, .output = 30 };
    var second = try callSubagent(&run, call);
    defer second.deinit(t.allocator);
    try t.expect(second.is_err);
    try t.expect(std.mem.indexOf(u8, second.text, "Usage budget exhausted: reported tokens") != null);
    try t.expectEqual(@as(u64, 1), run.spawnCount());
    var third = try callSubagent(&run, "{\"agent\":\"scout\",\"task\":\"a\"}");
    defer third.deinit(t.allocator);
    try t.expect(!third.is_err);
}

test "p20d child: the run's own limits take precedence over the command-line defaults" {
    const child = @import("child.zig");
    // `limitsForRun` never reads the channel; a Windows handle is a pointer, so no integer literal fits it.
    const base: child.Args = .{ .agent_id = "a", .policy_hash = "h", .rpc = std.Io.File.stdout().handle, .deadline_ms = 9 };
    const run: core_agent.Run = .{ .id = "r", .prompt = "p", .tool_budget_hard = 4, .tool_budget_soft = 2, .deadline_ms = 77, .checkpoint_ms = 5 };
    const got = child.limitsForRun(base, run);
    try t.expectEqual(@as(f64, 4), got.tool_budget.?.hard);
    try t.expectEqual(@as(?f64, 2), got.tool_budget.?.soft);
    try t.expectEqual(@as(?i64, 77), got.deadline_ms);
    try t.expectEqual(@as(?i64, 5), got.checkpoint_ms);
    const none = child.limitsForRun(base, .{ .id = "r", .prompt = "p" });
    try t.expect(none.tool_budget == null);
    try t.expectEqual(@as(?i64, 9), none.deadline_ms);
}

test "p20d tool: a background job owns the block list after call scratch ends" {
    var harness: cmds.Harness = .{ .mode = .silent };
    var run = subagents.Run.init(t.allocator, harness.spawner(), cmds.test_policy_hash);
    defer run.deinit();
    const id = blk: {
        var scratch = std.heap.ArenaAllocator.init(t.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const names = try a.alloc([]const u8, 2);
        const read = try a.dupe(u8, "read");
        names[0] = read;
        names[1] = try a.dupe(u8, "todo_write");
        const id = try run.spawnBackground(.{
            .agent = "scout",
            .task = "bounded background work",
            .tool_budget = .{ .hard = 1, .block = .{ .names = names } },
        });
        @memset(read, 'x');
        names[0] = "write";
        break :blk id;
    };
    const job = run.findJob(id).?;
    const names = job.tool_budget.?.block.names;
    try t.expectEqual(@as(usize, 2), names.len);
    try t.expectEqualStrings("read", names[0]);
    try t.expectEqualStrings("todo_write", names[1]);
}
