//! The `workflow` tool against pz's child-agent harness: real child processes,
//! no provider. A prompt tells its agent what to do (`ChildMode.scripted`).
const std = @import("std");
const iog = @import("iog");
const subagents = @import("subagents.zig");
const workflow = @import("workflow.zig");
const store = @import("workflow_store.zig");
const agent_defs = @import("subagent_agents.zig");
const plugin = @import("tools/plugin.zig");
const rpc = @import("agent.zig");
const tools = @import("tools.zig");

const testing = std.testing;
const policy_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const Fixture = struct {
    dirs: agent_defs.TestDirs,
    run: subagents.Run,
    flag: Flag = .{},

    const Flag = struct {
        on: std.atomic.Value(bool) = .init(false),
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), read).vt },
        fn read(self: *@This()) bool {
            return self.on.load(.acquire);
        }
    };

    fn spawn(_: ?*const anyopaque, alloc: std.mem.Allocator, agent_id: []const u8, hash: []const u8, cwd: ?[]const u8) !rpc.ChildProc {
        return rpc.ChildProc.spawnHarnessIn(alloc, @import("build_options").agent_child_harness_path, .scripted, agent_id, hash, cwd);
    }

    fn init(self: *Fixture) !void {
        self.* = .{ .dirs = try .init(), .run = .init(testing.allocator, .{ .context = null, .spawn_fn = spawn }, policy_hash) };
        errdefer self.dirs.deinit();
        try self.dirs.useFor(&self.run, &.{"scout"});
    }

    fn deinit(self: *Fixture) void {
        self.run.deinit();
        self.dirs.deinit();
    }

    /// The tool call the model makes, with `script` as a JSON text.
    fn call(self: *Fixture, script: []const u8, more: []const u8) !plugin.Outcome {
        const text = try std.json.Stringify.valueAlloc(testing.allocator, script, .{});
        defer testing.allocator.free(text);
        const args = try std.fmt.allocPrint(testing.allocator, "{{\"script\":{s}{s}}}", .{ text, more });
        defer testing.allocator.free(args);
        return self.raw(args);
    }

    fn raw(self: *Fixture, args_json: []const u8) !plugin.Outcome {
        const args = try std.json.parseFromSlice(std.json.Value, testing.allocator, args_json, .{});
        defer args.deinit();
        const ctx = plugin.Ctx{ .alloc = testing.allocator, .subagents = &self.run, .call_id = "c1", .cancel = &self.flag.cancel_src };
        return workflow.execute(&ctx, args.value);
    }

    fn expect(self: *Fixture, script: []const u8, more: []const u8, want: []const u8) !void {
        const out = try self.call(script, more);
        defer out.deinit(testing.allocator);
        errdefer std.debug.print("got: {s}\n", .{out.text});
        try testing.expect(!out.is_err);
        try testing.expect(std.mem.indexOf(u8, out.text, want) != null);
    }

    fn refuse(self: *Fixture, script: []const u8, want: []const u8) !void {
        const out = try self.call(script, "");
        defer out.deinit(testing.allocator);
        errdefer std.debug.print("got: {s}\n", .{out.text});
        try testing.expect(out.is_err);
        try testing.expect(std.mem.indexOf(u8, out.text, want) != null);
    }
};

test "WORKFLOW agents fan out, a phase joins them and the script's value comes back" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const out = try fx.call(
        \\export const meta = {
        \\  name: 'two_steps', // the { in a comment does not count
        \\  description: 'Ask three, then join "them }"',
        \\  phases: [{ title: 'Ask' }, 'Join'],
        \\}
        \\phase('Ask')
        \\const said = await parallel(['a', 'b', 'c'].map((x) => () => agent(`SAY:${x}${args.n}`, { label: `ask ${x}` })))
        \\phase('Join')
        \\const joined = await agent(`SAY:${said.join('+')}`, { label: 'join' })
        \\log(`joined ${said.length}`)
        \\return { joined, cwd: cwd.length > 0 }
    , ",\"args\":{\"n\":7}");
    defer out.deinit(testing.allocator);
    errdefer std.debug.print("got: {s}\n", .{out.text});
    try testing.expect(!out.is_err);
    try testing.expect(std.mem.startsWith(u8, out.text, "Workflow \"two_steps\" finished (4 agents, "));
    try testing.expect(std.mem.indexOf(u8, out.text, "{\n  \"joined\": \"a7+b7+c7\",\n  \"cwd\": true\n}") != null);
    try testing.expect(std.mem.endsWith(u8, out.text, "\n\nLog:\n- joined 3"));
    const details = try std.json.parseFromSlice(workflow.Details, testing.allocator, out.details_json.?, .{});
    defer details.deinit();
    const made = details.value.workflow;
    try testing.expectEqualStrings("Ask three, then join \"them }\"", made.description);
    try testing.expectEqual(workflow.FlowState.done, made.state);
    try testing.expectEqual(@as(usize, 2), made.phases.len);
    try testing.expectEqual(@as(?u8, 1), made.phase);
    try testing.expectEqual(@as(usize, 4), made.agents.len);
    try testing.expectEqualStrings("ask a", made.agents[0].stat.title);
    try testing.expectEqual(@as(?u8, 0), made.agents[0].phase);
    try testing.expectEqual(@as(?u8, 1), made.agents[3].phase);
}

test "WORKFLOW a schema gives the checked value, and an answer that never fits is an error" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.expect(
        \\const s = { type: 'object', properties: { n: { type: 'number' }, tags: { type: 'array', items: { type: 'string' } } }, required: ['n'] }
        \\const got = await agent('SAY:Sure! {"n": 4, "tags": ["x"]} Anything else?', { schema: s })
        \\return `${got.n + 1} ${got.tags[0]}`
    , "", "5 x");
    try testing.expectEqual(@as(u64, 1), fx.run.spawnCount());
    try fx.refuse(
        \\return agent('SAY:{"n":"four"}', { label: 'count', schema: { type: 'object', properties: { n: { type: 'integer' } } } })
    , "count: the answer never fitted its schema (answer.n must be integer, not string)");
    // The first answer and two corrections.
    try testing.expectEqual(@as(u64, 4), fx.run.spawnCount());
}

test "WORKFLOW a failed agent is retried, then null, and the others go on" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.expect(
        \\const r = await parallel([() => agent('DIE', { label: 'bad' }), () => agent('SAY:ok'), () => { throw new Error('own mistake') }])
        \\const p = await pipeline([1, 2], (x) => agent(`SAY:${x}`), (said, item, i) => `${said}/${item}/${i}`)
        \\return JSON.stringify([r, p])
    , ",\"agentRetries\":1", "[[null,\"ok\",null],[\"1/1/0\",\"2/2/1\"]]\n\nLog:");
    // Two tries of the bad one, and three agents that answered.
    try testing.expectEqual(@as(u64, 5), fx.run.spawnCount());
    const out = try fx.call("await parallel([() => agent('DIE', { label: 'bad' }), () => { throw new Error('own mistake') }]); return 'x'", ",\"agentRetries\":0");
    defer out.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, out.text, "- bad gave no answer: ") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "- parallel task 2 failed: own mistake") != null);
}

test "WORKFLOW what pz cannot do is refused with the way around it, and errors name the script's line" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.refuse("return parallel([() => agent('SAY:x', { isolation: 'worktree' })])", "pz has no `isolation` option");
    try fx.refuse("await checkpoint('go on?')", "Ask the user in the chat first");
    try fx.refuse("return agent('')", "must not be empty");
    try fx.refuse("import fs from 'fs'\nreturn 1", "the only export is `export const meta");
    try fx.refuse("export const meta = {}\nexport default async () => 1", "the only export is `export const meta");
    try fx.refuse("return agent('SAY:x', { tools: ['read'] })", "agent(): there is no `tools` option. It takes label, phase, schema, model, tier, agentType, timeoutMs.");
    try fx.refuse("export const meta = makeMeta()", "workflow: the script starts with");
    try fx.refuse("", "workflow: the script is empty");
    try fx.refuse("export const meta = { name: 'x' }\n\nconst a = 1\nnope(a)", "script line 4");
    try fx.refuse("export const meta = { name: 'x' }\nconst = 2", "script line 2");
    try fx.refuse("return agent('SAY:x', { tier: 'huge' })", "no model tier \"huge\"");
    try fx.refuse("return agent('SAY:x', { agentType: 'nobody' })", "nobody");
    try fx.refuse("await new Promise(() => {})", "can never settle");
    try testing.expectEqual(@as(u64, 0), fx.run.spawnCount());
    const none = try fx.raw("{}");
    defer none.deinit(testing.allocator);
    try testing.expectEqualStrings("workflow: pass `script`, or the `name` of a saved workflow", none.text);
    const typo = try fx.call("return 1", ",\"async\":true");
    defer typo.deinit(testing.allocator);
    try testing.expectEqualStrings("workflow: there is no `async`. It takes script or name, args, save, background and concurrency", typo.text);
    // A line of a prompt that starts like a module is a prompt.
    try fx.expect("return `Do this:\nexport the numbers\nimport nothing`.length", "", "42");
    // A fence and a missing meta are no reason to fail.
    try fx.expect("```js\nreturn 'fenced'\n```", "", "fenced");
    try fx.expect("return [budget.total, budget.remaining() > 1e9, typeof process.cwd()]", "", "\"string\"");
}

test "WORKFLOW agents get the session's model, a tier, their own type and no tools to start more" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    // A tier is used when a script names it, and not before.
    try fx.dirs.write("agent/workflows/model-tiers.json", "{\"tiers\":{\"medium\":\"acme/m\",\"big\":\"acme/b\"}}");
    try fx.run.setOwnModel("hub", "box/qwen");
    try fx.dirs.write("agent/workflows/settings.json", "{\"defaultAgentRetries\":0,\"excludeSubagentTools\":[\"subagent\",\"hub_spawn\"],\"persistAgentSessions\":false}");
    try fx.dirs.write("agent/agents/typed.md", "---\nname: typed\ndescription: Typed\nmodel: acme/own\nthinking: low\n---\nYou are typed.\n");
    try fx.expect(
        \\return (await parallel([
        \\  () => agent('one'), () => agent('two', { tier: 'big', thinking: 'high' }),
        \\  () => agent('three', { model: 'acme/x' }), () => agent('four', { agentType: 'typed' }),
        \\])).join('\n')
    , "",
        \\hub/box/qwen||workflow,subagent,hub_spawn
        \\acme/b|high|workflow,subagent,hub_spawn
        \\acme/x||workflow,subagent,hub_spawn
        \\acme/own|low|workflow,subagent,hub_spawn
    );
    try testing.expectEqualStrings("typed", fx.run.jobList()[3].agent_id);
    try fx.dirs.write("agent/workflows/settings.json", "{broken");
    try fx.refuse("return 1", "workflows/settings.json cannot be read");
}

test "WORKFLOW no more agents work at once than asked, and a stop ends them all" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const out = try fx.call("export const meta = { name: 'long' }\nreturn parallel(Array.from({ length: 5 }, (_, i) => () => agent('HANG ' + i)))", ",\"background\":true,\"concurrency\":2");
    defer out.deinit(testing.allocator);
    try testing.expect(!out.is_err);
    try testing.expectEqualStrings("The workflow runs in the background as workflow-1. Collect its result with bg_wait({ id: \"workflow-1\" }).", out.text);
    const flow = fx.run.findFlow("workflow-1").?;
    const deadline = iog.unixMilli() + 20_000;
    while (iog.unixMilli() < deadline) {
        flow.hold();
        const ready = flow.members.items.len == 2 and flow.queued == 3;
        flow.release();
        if (ready) break;
        try iog.sleepNs(5 * std.time.ns_per_ms);
    } else return error.NeverStarted;
    try testing.expectEqual(@as(u64, 2), fx.run.spawnCount());
    try testing.expect(fx.run.works());
    // The agents are the workflow's: `bg_wait` waits for the workflow.
    const ctx = plugin.Ctx{ .alloc = testing.allocator, .subagents = &fx.run };
    const short = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":\"workflow-1\",\"timeoutMs\":30}", .{});
    defer short.deinit();
    const early = try subagents.executeBgWait(&ctx, short.value);
    defer early.deinit(testing.allocator);
    try testing.expectEqualStrings("workflow-1 still works. Call bg_wait again for its result.", early.text);
    flow.stop_requested.store(true, .release);
    const all = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"all\":true,\"timeoutMs\":20000}", .{});
    defer all.deinit();
    const late = try subagents.executeBgWait(&ctx, all.value);
    defer late.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, late.text, "Waited "));
    try testing.expect(std.mem.indexOf(u8, late.text, "for 1 async run(s).") != null);
    try testing.expect(std.mem.indexOf(u8, late.details_json.?, "\"workflows\":[{\"id\":\"workflow-1\",\"name\":\"long\",\"state\":\"canceled\",\"agents\":2}]") != null);
    // Its result was handed over: the next wait for all does not repeat it.
    const next = try subagents.executeBgWait(&ctx, all.value);
    defer next.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, next.text, "workflow-1") == null);
    try testing.expect(std.mem.indexOf(u8, late.text, "workflow-1: Workflow \"long\" was stopped (2 agents, ") != null);
    try testing.expectEqual(workflow.FlowState.stopped, flow.getState());
    for (fx.run.jobList()) |job| try testing.expect(job.getState().terminal());
    try testing.expect(!fx.run.works());
}

test "WORKFLOW agents wait for the session's limit of agents, and a limit of none is an error" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.run.max_active_async = 1;
    try fx.expect("return (await parallel([1, 2, 3].map((i) => () => agent('SAY:' + i)))).join('')", "", "123");
    fx.run.max_active_async = 0;
    try fx.refuse("return agent('SAY:x')", "capacity exhausted: 0/0 used");
}

test "WORKFLOW Esc in the foreground, a runaway script and the agent limit end the run" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const Presser = struct {
        fn press(f: *Fixture) void {
            const deadline = iog.unixMilli() + 20_000;
            while (f.run.spawnCount() == 0 and iog.unixMilli() < deadline) iog.sleepNs(5 * std.time.ns_per_ms) catch {};
            f.flag.on.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Presser.press, .{&fx});
    try fx.refuse("return agent('HANG')", "was stopped before it finished");
    thread.join();
    // The flag still stands: a loop without an await sees it too.
    try fx.refuse("while (true) {}", "was stopped before it finished");
    fx.flag.on.store(false, .release);
    const out = try fx.call("return parallel([1, 2, 3].map((i) => () => agent('SAY:' + i)))", ",\"maxAgents\":2");
    defer out.deinit(testing.allocator);
    try testing.expect(out.is_err);
    try testing.expect(std.mem.indexOf(u8, out.text, "reached its limit of 2 agents") != null);
    // What an agent said before the script failed is not lost.
    const kept = try fx.call("await agent('SAY:first', { label: 'one' }); throw new Error('own')", "");
    defer kept.deinit(testing.allocator);
    try testing.expect(kept.is_err);
    try testing.expect(std.mem.endsWith(u8, kept.text, "The agents that finished said:\n\none:\nfirst"));
    const loop = try fx.call("while (true) { try { await agent('SAY:x') } catch {} }", ",\"maxAgents\":1");
    defer loop.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, loop.text, "kept calling agent() after it was refused, so it was ended. The last reason: The workflow reached its limit of 1 agents") != null);
    // One mistake in many calls is that mistake, not a flood.
    try fx.refuse("return parallel(Array.from({ length: 90 }, (_, i) => () => agent('SAY:' + i, { agentType: 'reviwer' })))", "reviwer");
    // An agent nobody waits for does not outlive the script.
    try fx.expect("agent('HANG'); await agent('SAY:x'); return 'done'", "", "done");
    for (fx.run.jobList()) |job| try testing.expect(job.getState().terminal());
}

test "WORKFLOW a script is saved under its name, listed, run again and used by another one" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const saved = try fx.call("export const meta = { name: 'greet', description: 'Say hello' }\nreturn agent(`SAY:hello ${args.who}`)", ",\"save\":true,\"args\":\"{\\\"who\\\":\\\"you\\\"}\"");
    defer saved.deinit(testing.allocator);
    errdefer std.debug.print("got: {s}\n", .{saved.text});
    try testing.expect(std.mem.indexOf(u8, saved.text, "hello you") != null);
    try testing.expect(std.mem.indexOf(u8, saved.text, "Run it again with {\"name\":\"greet\"} or /workflows greet.") != null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try workflow.listSaved(arena.allocator(), fx.run.agent_dirs.?);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("greet", list[0].name);
    try testing.expectEqualStrings("Say hello", list[0].description);
    const again = try fx.raw("{\"name\":\"greet\",\"args\":{\"who\":\"again\"}}");
    defer again.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, again.text, "Workflow \"greet\" finished"));
    try testing.expect(std.mem.indexOf(u8, again.text, "hello again") != null);
    try fx.expect("export const meta = { name: 'outer' }\nreturn 'outer: ' + await workflow('greet', { who: 'inner' })", "", "outer: hello inner");
    try testing.expectEqualStrings("outer", fx.run.findFlow("workflow-3").?.name.text());
    const unknown = try fx.raw("{\"name\":\"../greet\"}");
    defer unknown.deinit(testing.allocator);
    try testing.expect(unknown.is_err);
    try testing.expectEqualStrings("workflow: No saved workflow is named \"../greet\". Saved: greet.", unknown.text);
    // The name of a script that is only used is not the name to save under.
    const spawned = fx.run.spawnCount();
    const nameless = try fx.call("return workflow('greet', { who: 'x' })", ",\"save\":true");
    defer nameless.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, nameless.text, "`save` needs `export const meta") != null);
    const bad = try fx.call("export const meta = { name: 'no good' }\nreturn agent('SAY:x')", ",\"save\":true");
    defer bad.deinit(testing.allocator);
    try testing.expect(bad.is_err and std.mem.indexOf(u8, bad.text, "Nothing was saved or run") != null);
    try testing.expectEqual(spawned, fx.run.spawnCount());
    const outer = try fx.call("export const meta = { name: 'outer' }\nreturn (await pipeline(['a', 'b'], (who) => workflow('greet', { who }))).join('+')", ",\"save\":true");
    defer outer.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, outer.text, "hello a+hello b") != null);
    const kept = (try store.load(arena.allocator(), fx.run.agent_dirs.?, "greet")).?;
    try testing.expect(std.mem.indexOf(u8, kept.script, "SAY:hello") != null);
    try fx.refuse("return workflow('outer')", "cannot start a third");
    const replaced = try fx.call("export const meta = { name: 'greet' }\nreturn 2", ",\"save\":true");
    defer replaced.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, replaced.text, "The one it replaces is in greet.json.bak.") != null);
}

test "WORKFLOW half an emoji, a deep value, the script's own names and console.log do not end a run" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const out = try fx.call(
        \\const half = '\u{1F600}'.slice(0, 1)
        \\log(`cut ${half}`); console.log('said', 1)
        \\const said = await agent(`SAY:got ${half}`, { label: `l${half}` })
        \\return `end ${half} ${said}`
    , "");
    defer out.deinit(testing.allocator);
    errdefer std.debug.print("got: {s}\n", .{out.text});
    try testing.expect(!out.is_err);
    try testing.expect(std.mem.indexOf(u8, out.text, "end \u{fffd} got \u{fffd}") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "- cut \u{fffd}") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "said") != null);
    try fx.expect("let x = 0; for (let i = 0; i < 300; i++) x = [x]; return x", "", "[[[[");
    const deep = try fx.call("return args", ",\"args\":" ++ ("[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "[[[[[[[[[[" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]]]]]]]]]]" ++ "]"));
    defer deep.deinit(testing.allocator);
    try testing.expectEqualStrings("workflow: `args` is nested too deep", deep.text);
    try fx.expect("function readJson() { return 'mine' }\nfunction log() { return 'own' }\nconst v = await agent('SAY:{\"a\":1}', { schema: { type: 'object' } })\nreturn [readJson(), log(), v.a].join()", "", "mine,own,1");
}

test "WORKFLOW a model that refuses is not asked again, and the result says which tier it was" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.dirs.write("agent/workflows/model-tiers.json", "{\"tiers\":{\"medium\":\"acme/m\"}}");
    const out = try fx.call("return await agent('REFUSE', { label: 'look', tier: 'medium' })", ",\"agentRetries\":3");
    defer out.deinit(testing.allocator);
    errdefer std.debug.print("got: {s}\n", .{out.text});
    try testing.expectEqual(@as(u64, 1), fx.run.spawnCount());
    try testing.expect(std.mem.indexOf(u8, out.text, "- look gave no answer: acme/m refused the request: No providers with tools available. It is the \"medium\" tier of workflows/model-tiers.json. agent() takes another one as `model`.") != null);
}

test "TAGS a tagged agent takes the next model when one refuses, and a private session has no other" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.dirs.write("agent/model-tags.json",
        \\{"tags":{"private":["hub/box/qwen","hub/shed/deep"],"fast":["hub/refuses","hub/flash"],"gone":["hub/refuses","other/refuses"]}}
    );
    var lock: @import("model_tags.zig").Lock = .{};
    fx.run.lock = &lock;
    try fx.run.setOwnModel("hub", "big");
    // Each of the five agents counts once, also the one that changed its model.
    try fx.expect(
        \\return (await parallel([() => agent('one'), () => agent('two', { model: 'fast' }), () => agent('three', { model: 'private' }),
        \\  () => agent('four', { model: 'hub/flash:low' })])).map((said) => said.split('|')[0]).join('\n')
    , "", "hub/big\nhub/flash\nhub/box/qwen\nhub/flash:low");
    try testing.expectEqualStrings("hub/flash", fx.run.jobList()[1].model().?);
    const gone = try fx.call("return await agent('five', { label: 'five', model: 'gone' })", ",\"agentRetries\":0");
    defer gone.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, gone.text, "- five gave no answer: other/refuses refused the request: No providers with tools available.") != null);
    try testing.expectEqual(@as(u64, 5), fx.run.spawnCount());
    // Private: the own model is not, and nothing starts.
    lock.set(true);
    try fx.refuse("return agent('six')", "This session is private, and hub/big is not tagged \"private\". Private models: hub/box/qwen, hub/shed/deep.");
    try fx.refuse("return agent('seven', { model: 'fast' })", "No model in model-tags.json has the tags: fast, private.");
    try fx.refuse("return agent('eight', { model: 'hub/flash' })", "hub/flash is not tagged");
    try testing.expectEqual(@as(u64, 5), fx.run.spawnCount());
    try fx.run.setOwnModel("hub", "shed/deep");
    try fx.expect("return Promise.all([agent('nine'), agent('ten', { model: 'private' })].map(async (p) => (await p).split('|')[0]))", "", "hub/shed/deep");
    for (fx.run.jobList()[5..]) |job| {
        try testing.expectEqualStrings("hub/shed/deep", job.model().?);
        // The child gets the lock as well.
        try testing.expect(subagents.requestFor(fx.run.child_profile, job).private);
    }
    try testing.expect(!subagents.requestFor(fx.run.child_profile, fx.run.jobList()[0]).private);
    // A file that cannot be read starts nothing.
    try fx.dirs.write("agent/model-tags.json", "{\"tags\":");
    try fx.refuse("return agent('eleven')", "model-tags.json cannot be read");
}

test "TAGS a message to an agent reaches the next model too, and a session that became private gives it no other" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.dirs.write("agent/model-tags.json", "{\"tags\":{\"slow\":[\"hub/refuses-late\",\"hub/waits\"]}}");
    var lock: @import("model_tags.zig").Lock = .{};
    fx.run.lock = &lock;
    const args: subagents.SubagentArgs = .{ .agent = "scout", .task = "look", .model = "slow", .background = true };
    const first = try testing.allocator.dupe(u8, try fx.run.spawnBackground(args));
    defer testing.allocator.free(first);
    try fx.run.steer(first, "look left");
    const job = fx.run.findJob(first).?;
    const deadline = iog.unixMilli() + 20_000;
    while (!job.getState().terminal() and iog.unixMilli() < deadline) try iog.sleepNs(5 * std.time.ns_per_ms);
    try testing.expectEqualStrings("heard: look left", job.result orelse job.err_msg orelse "nothing");
    try testing.expectEqualStrings("hub/waits", job.model().?);
    // The same once more, and the person says `/private` while it works.
    const second = try testing.allocator.dupe(u8, try fx.run.spawnBackground(args));
    defer testing.allocator.free(second);
    lock.set(true);
    try testing.expectEqual(@as(usize, 1), fx.run.openAgents());
    try fx.run.steer(second, "look left");
    const open = fx.run.findJob(second).?;
    while (!open.getState().terminal() and iog.unixMilli() < deadline) try iog.sleepNs(5 * std.time.ns_per_ms);
    try testing.expectEqual(subagents.JobState.err, open.getState());
    try testing.expectEqualStrings("hub/refuses-late", open.model().?);
    try testing.expectEqual(@as(usize, 0), fx.run.openAgents());
}

test "PZZ-23 an agent runs from its start to its end" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expect(!fx.run.agentsRun());
    const id = try testing.allocator.dupe(u8, try fx.run.spawnBackground(.{ .agent = "scout", .task = "look", .model = "hub/waits", .background = true }));
    defer testing.allocator.free(id);
    try testing.expect(fx.run.agentsRun());
    try fx.run.steer(id, "look left");
    const job = fx.run.findJob(id).?;
    const deadline = iog.unixMilli() + 20_000;
    while (!job.getState().terminal() and iog.unixMilli() < deadline) try iog.sleepNs(5 * std.time.ns_per_ms);
    try testing.expect(!fx.run.agentsRun());
}

test "WORKFLOW the helpers count votes, scores and rounds" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.expect(
        \\const v = await verify('SAY:{"real": true, "reason": "seen"}', { reviewers: 2, threshold: 1 })
        \\const best = await judgePanel(['SAY:{"score": 3}', 'SAY:{"score": 8}'], { judges: 1 })
        \\const g = await gate(async (hint, n) => n, (n) => ({ ok: n === 2, feedback: 'more' }))
        \\const all = await loopUntilDry({ round: async (i) => (i < 2 ? [i, 0] : []) })
        \\const r = await retry(async (i) => { if (i === 0) throw new Error('once'); return i === 1 ? null : i })
        \\return JSON.stringify([v.real, v.total, best.index, best.score, g, all, r])
    , "", "[true,2,1,8,{\"ok\":true,\"value\":2,\"attempts\":2},[0,1],2]");
}
