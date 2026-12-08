//! CM-5: `tools.*` and nested dispatch through pz's tool pipeline.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.1 (the pipeline of one call), §1.3 (the prelude's
//! tool table), §1.4 (the host half), §1.6 (`toScriptValue`), §3.5 (decision D-5a: the VM runs on
//! the loop thread and nested calls are synchronous) and package CM-5. Selected with
//! `zig build test -Dtest-filter=CM5`.
//!
//! Every test here runs a real script in a real QuickJS context (`src/core/codemode/engine.zig`),
//! and every nested call it makes goes through `src/core/codemode/bridge.zig` into `tools.Nested`,
//! which is `loop.runTool` — the *same* entry point a model's direct tool call takes. That is what
//! the acceptance tests are for: a `tools.read` that only reached the registry would prove nothing
//! about the policy registry, the argument validation or the path resolution a direct call gets.
//!
//! The registry is the real Pi-profile one (`builtin.Runtime`, so `read`, `bash`, `edit`, … are the
//! shipped handlers) plus the test's own MCP-shaped fixtures, which are the shapes Pi's
//! `toScriptValue` distinguishes: a tool with an `outputSchema` that reports a failure in its
//! fields, and a tool that blocks until its cancel source fires.

const std = @import("std");
const iog = @import("iog");
const codemode = @import("../core/codemode/mod.zig");
const bridge = @import("../core/codemode/bridge.zig");
const catalogue_mod = @import("../core/tools/codemode_catalogue.zig");
const tools = @import("../core/tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const loop = @import("../core/loop.zig");

const Engine = codemode.engine.Engine;
const Drain = codemode.engine.Drain;
const types = codemode.types;
const testing = std.testing;

/// Pi's own tool order for a Pi-profile run, so the fixture registry is the shipped surface.
const pi_order: []const []const u8 = &.{ "read", "bash", "edit", "write", "grep", "find", "ls", "powershell", "todo_write", "todo_read" };

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

/// A Pi-profile run's options, which is what the nested calls inherit: `pi_turns` on, so the
/// argument shapes, the path resolution and the approval behaviour are Pi's.
fn opts(a: std.mem.Allocator, reg: tools.Registry, mode: *Mode, cwd: []const u8) loop.Opts {
    return .{
        .alloc = a,
        .sid = "cm5-session",
        .pi_turns = true,
        .cwd = cwd,
        .prompt = "test",
        .model = "cm5-model",
        .provider_label = "cm5-provider",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    };
}

/// One test's world: the real Pi registry plus the fixtures, the catalogue the prelude's tool table
/// is rendered from, and the JSON text it parses. Everything is arena-allocated, so a test reads
/// build → run → drop. The runtime is created in the arena because its registry entries point at
/// its own `dispatch` field (`builtin.zig:560`), which must not move.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    runtime: *builtin_tools.Runtime,
    reg: tools.Registry,
    catalogue: catalogue_mod.Catalogue,
    tools_json: []const u8,

    /// Built in place: the runtime and the catalogue both keep allocator handles and entry pointers
    /// into `self`, so a `Fixture` returned by value would leave them pointing at a dead frame.
    fn init(self: *Fixture, backing: std.mem.Allocator, extra: []const tools.Entry) !void {
        self.arena = std.heap.ArenaAllocator.init(backing);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        self.runtime = try a.create(builtin_tools.Runtime);
        self.runtime.* = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
        const base = self.runtime.registry();
        const entries = try a.alloc(tools.Entry, base.entries.len + extra.len);
        @memcpy(entries[0..base.entries.len], base.entries);
        @memcpy(entries[base.entries.len..], extra);
        self.reg = tools.Registry.init(entries);

        self.catalogue = try catalogue_mod.Catalogue.init(a, self.reg);
        self.tools_json = try bridge.toolsJson(a, &self.catalogue);
    }

    fn deinit(self: *Fixture) void {
        self.catalogue.deinit();
        self.runtime.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// A tool whose result reports a failure in its fields and carries structured content — Pi's MCP
/// shape (`execute.js:417-425`): `isError: true` *and* `structuredContent`, which a script receives
/// as a resolved object.
const Flaky = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    alloc: std.mem.Allocator,

    fn run(self: *@This(), call: tools.Call, _: *tools.Sink) anyerror!tools.Result {
        const a = self.alloc;
        const text = try a.dupe(u8, "echo failed: input was rejected");
        var res = try tools.shared.buildResult(a, call.id, call.at_ms, text, std.math.maxInt(usize), text.len);
        errdefer tools.shared.deinitResult(a, res);
        res.final = .{ .failed = .{ .code = 1, .kind = .exec, .msg = res.out[0].chunk } };
        res.is_error = true;
        res.structured_json = try a.dupe(u8, "{\"isError\":true,\"reason\":\"input was rejected\"}");
        res.structured_owned = true;
        return res;
    }
};

/// A tool that blocks until its cancel source fires, and reports what happened in its fields. It is
/// the only way to prove a cancel or a deadline reaches a tool that is already running: pz's tools
/// block the loop thread (decision D-5a), so the interrupt handler cannot preempt one.
const Slow = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    alloc: std.mem.Allocator,
    /// The script's cancel flag, armed the moment the tool starts: the tool is then the only thing
    /// that can observe the flag, which is exactly the case under test.
    script: *ScriptCancel,
    /// A clock the tool moves past the deadline, so the deadline path is provable without sleeping.
    clock: ?*TestClock = null,
    entered: bool = false,
    saw_cancel: bool = false,
    polls: u32 = 0,

    fn run(self: *@This(), call: tools.Call, _: *tools.Sink) anyerror!tools.Result {
        self.entered = true;
        self.script.armed = true;
        if (self.clock) |clock| clock.now = 5000;
        while (self.polls < 100_000) {
            self.polls += 1;
            if (call.cancel) |cancel| {
                if (cancel.isCanceled()) {
                    self.saw_cancel = true;
                    break;
                }
            }
        }
        const a = self.alloc;
        const text = try a.dupe(u8, if (self.saw_cancel) "stopped by the script's cancel" else "never cancelled");
        var res = try tools.shared.buildResult(a, call.id, call.at_ms, text, std.math.maxInt(usize), text.len);
        errdefer tools.shared.deinitResult(a, res);
        res.final = .{ .failed = .{ .code = null, .kind = .exec, .msg = res.out[0].chunk } };
        res.is_error = true;
        return res;
    }
};

/// One cancel predicate seen through both vtables: the engine's `Cancel` (its interrupt handler)
/// and `tools.CancelSrc` (what a tool polls). A script's cancel is one flag; pz adapts it twice.
const ScriptCancel = struct {
    cancel: codemode.engine.Cancel = .{ .vt = &codemode.engine.Cancel.Bind(@This(), canceled).vt },
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
    /// False until something is already inside a nested call, so the flag cannot fire during the
    /// script's own evaluation.
    armed: bool = false,
    polls: u32 = 0,

    fn canceled(self: *@This()) bool {
        if (!self.armed) return false;
        self.polls += 1;
        return self.polls > 2;
    }
};

/// A policy registry that refuses every call: the loop's own `ToolAuth` seam. A nested call that
/// reaches it proves it went through `runTool` and not straight to the registry, which is what
/// Pi's permission check and pz's policy layer both require (`execute.js:455-481`).
const DenyAll = struct {
    tool_auth: loop.ToolAuth = .{ .vt = &loop.ToolAuth.Bind(@This(), check).vt },
    calls: usize = 0,

    fn check(self: *@This(), _: []const u8, _: []const u8, _: tools.Kind, _: []const u8, _: tools.Call.Args) anyerror!void {
        self.calls += 1;
        return error.PolicyDenied;
    }
};

/// A clock the test moves by hand: the deadline must be provable without sleeping.
const TestClock = struct {
    clock: codemode.engine.Clock = .{ .vt = &codemode.engine.Clock.Bind(@This(), nowMs).vt },
    now: i64 = 1000,

    fn nowMs(self: *@This()) i64 {
        return self.now;
    }
};

/// An MCP-shaped fixture entry: the handler is a `tools.Dispatch`, the arguments are the server's
/// own JSON, and the name is the published `mcp__<server>__<tool>`. `output_schema` is Pi's
/// `outputSchema`: a tool that declares one resolves to its `structuredContent`.
fn mcpEntry(
    name: []const u8,
    desc: []const u8,
    dispatch: *tools.Dispatch,
    output_schema: ?[]const u8,
) tools.Entry {
    return .{
        .name = name,
        .kind = .mcp,
        .spec = .{
            .kind = .mcp,
            .desc = desc,
            .params = &.{},
            .schema_json = "{\"type\":\"object\"}",
            .output_schema_json = output_schema,
            .out = .{ .max_bytes = 64 * 1024, .stream = false },
            .timeout_ms = 0,
            .destructive = false,
        },
        .dispatch = dispatch,
    };
}

/// Runs `code` to its end through the engine and the loop's nested dispatcher. The caller keeps
/// `fixture` and `nested` alive; the report borrows the engine.
fn runScript(
    engine: *Engine,
    fixture: *Fixture,
    nested: *loop.NestedTools,
    code: []const u8,
    cancel: ?*tools.CancelSrc,
) !Drain {
    try engine.start(code);
    return bridge.serve(engine, &nested.nested, .{ .catalogue = &fixture.catalogue }, cancel);
}

/// The JSON value a script returned, parsed with the test's allocator. A failed run prints its
/// failure first, so a broken script is diagnosable from the test output.
fn returnedValue(a: std.mem.Allocator, engine: *Engine) !std.json.Parsed(std.json.Value) {
    const report = engine.report();
    if (!report.ok) {
        if (report.failure) |failure| {
            std.debug.print("CM5: the script failed: {s}: {s}\n", .{ failure.name orelse "Error", failure.message });
        }
        return error.ScriptFailed;
    }
    return std.json.parseFromSlice(std.json.Value, a, report.value_json orelse return error.MissingValue, .{});
}

test "CM5 tools: a script awaiting tools.read gets the file text" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "note.txt", "alpha\nbeta\n");

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};

    // The same call as a direct model call, so the assertion is about the *script's* copy of a text
    // the real `read` produced — not about a string the test made up.
    const direct = try loop.runTool(opts(aa, fixture.reg, &mode, cwd), .{
        .id = "direct",
        .name = "read",
        .args = "{\"path\":\"note.txt\"}",
    });
    defer direct.deinit(aa);
    try testing.expect(!direct.is_err);
    try testing.expect(std.mem.indexOf(u8, direct.output, "alpha") != null);

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    const verdict = try runScript(
        &engine,
        &fixture,
        &nested,
        "const file = await tools.read({ path: 'note.txt' });\nreturn file;",
        null,
    );
    try testing.expectEqual(Drain.done, verdict);
    // The queue was answered and emptied: nothing is left waiting.
    try testing.expectEqual(@as(usize, 0), engine.pendingCount());

    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    // `read` declares an `outputSchema`, so the call resolves to its `structuredContent` — the text
    // block Pi's `toReadOutput` returns, which for a text file is the file's text.
    try testing.expectEqualStrings(direct.output, parsed.value.string);
}

test "CM5 tools: a tool that reports failure in its fields resolves" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var flaky = Flaky{ .alloc = aa };
    const entries = [_]tools.Entry{mcpEntry("mcp__s__flaky", "A tool that reports a failure in its fields", &flaky.dispatch, "{\"type\":\"object\"}")};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, "."));
    const code =
        \\const result = await tools.mcp__s__flaky({ query: "x" });
        \\return { isError: result.isError, reason: result.reason };
    ;
    const verdict = try runScript(&engine, &fixture, &nested, code, null);
    try testing.expectEqual(Drain.done, verdict);

    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    // Pi (`execute.js:417-425`): an `outputSchema` tool with `structuredContent` resolves to that
    // object, *also* when the result reports a failure — the script checks the fields.
    const object = parsed.value.object;
    try testing.expect(object.get("isError").?.bool);
    try testing.expectEqualStrings("input was rejected", object.get("reason").?.string);
}

test "CM5 tools: an isError result without structured content rejects with the tool's text" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};

    // What the real `read` says about a missing file, as a direct call.
    const direct = try loop.runTool(opts(aa, fixture.reg, &mode, cwd), .{
        .id = "direct",
        .name = "read",
        .args = "{\"path\":\"missing.txt\"}",
    });
    defer direct.deinit(aa);
    try testing.expect(direct.is_err);

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    const code =
        \\try {
        \\  await tools.read({ path: "missing.txt" });
        \\  return "resolved";
        \\} catch (error) {
        \\  return error.message;
        \\}
    ;
    const verdict = try runScript(&engine, &fixture, &nested, code, null);
    try testing.expectEqual(Drain.done, verdict);

    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    try testing.expectEqualStrings(direct.output, parsed.value.string);
}

test "CM5 tools: an unknown tool throws Pi's error text" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, "."));
    // The prelude's guard (`prelude:226-250`) throws at property access, so no call is issued: the
    // script's promise rejects before the host sees anything.
    const verdict = try runScript(&engine, &fixture, &nested, "return await tools.rea({});", null);
    try testing.expectEqual(Drain.done, verdict);
    try testing.expectEqual(@as(usize, 0), engine.pendingCount());

    const report = engine.report();
    try testing.expect(!report.ok);
    const failure = report.failure orelse return error.MissingFailure;
    try testing.expectEqualStrings("TypeError", failure.name orelse return error.MissingName);
    try testing.expectEqualStrings(
        "tools.rea does not exist. Did you mean tools.read, tools.todo_read? ALL_TOOLS lists every tool; searchTools(query) finds tools by topic. Check for a member with \"rea\" in tools.",
        failure.message,
    );
}

test "CM5 tools: cancel during a nested call stops it" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var script = ScriptCancel{};
    var slow = Slow{ .alloc = aa, .script = &script };
    const entries = [_]tools.Entry{mcpEntry("mcp__s__slow", "A tool that blocks until it is cancelled", &slow.dispatch, null)};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};

    var engine = try Engine.init(a, .{
        .tools_json = fixture.tools_json,
        .cancel = &script.cancel,
    });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, "."));
    const verdict = try runScript(&engine, &fixture, &nested, "return await tools.mcp__s__slow({});", &script.cancel_src);

    // The tool that was already running is what stopped: the script's flag reached it through
    // `tools.Nested`, and the engine reported the abort afterwards.
    try testing.expect(slow.entered);
    try testing.expect(slow.saw_cancel);
    try testing.expectEqual(Drain.crashed, verdict);
    const failure = engine.report().failure orelse return error.MissingFailure;
    try testing.expectEqual(types.FailureKind.aborted, failure.kind);
    try testing.expectEqualStrings("Execution aborted", failure.message);
}

test "CM5 tools: the deadline stops a nested call" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var clock = TestClock{};
    var script = ScriptCancel{};
    var slow = Slow{ .alloc = aa, .script = &script, .clock = &clock };
    const entries = [_]tools.Entry{mcpEntry("mcp__s__slow", "A tool that blocks until it is cancelled", &slow.dispatch, null)};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};

    // No script cancel at all: only `// @options: {"timeout_ms": 50}` can stop this run, and the
    // tool moves the clock past it while it runs.
    var engine = try Engine.init(a, .{
        .tools_json = fixture.tools_json,
        .clock = &clock.clock,
        .timeout_ms = 50,
    });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, "."));
    const verdict = try runScript(&engine, &fixture, &nested, "return await tools.mcp__s__slow({});", null);

    try testing.expect(slow.entered);
    try testing.expect(slow.saw_cancel);
    try testing.expectEqual(Drain.crashed, verdict);
    const failure = engine.report().failure orelse return error.MissingFailure;
    try testing.expectEqual(types.FailureKind.timeout, failure.kind);
    try testing.expectEqualStrings("Execution timed out after 50 ms", failure.message);
}

test "CM5 tools: ALL_TOOLS lists the callable tools" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var flaky = Flaky{ .alloc = aa };
    const entries = [_]tools.Entry{mcpEntry("mcp__s__flaky", "A tool that reports a failure in its fields", &flaky.dispatch, "{\"type\":\"object\"}")};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, "."));
    const code =
        \\return {
        \\  names: ALL_TOOLS.map(function (tool) { return tool.name; }).join(","),
        \\  sample: ALL_TOOLS[0].description,
        \\};
    ;
    const verdict = try runScript(&engine, &fixture, &nested, code, null);
    try testing.expectEqual(Drain.done, verdict);
    try testing.expectEqual(@as(usize, 0), engine.pendingCount());

    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    const object = parsed.value.object;
    // One entry per callable tool, in registry order, under the identifiers a script calls.
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(aa);
    for (fixture.catalogue.entries, 0..) |entry, i| {
        if (i != 0) try expected.append(aa, ',');
        try expected.appendSlice(aa, entry.js_name);
    }
    try testing.expectEqualStrings(expected.items, object.get("names").?.string);
    try testing.expect(std.mem.startsWith(u8, object.get("names").?.string, "read,bash,edit,write"));
    try testing.expect(std.mem.indexOf(u8, object.get("names").?.string, "mcp__s__flaky") != null);
    try testing.expect(std.mem.indexOf(u8, object.get("names").?.string, "codemode") == null);
    // Pi's `ALL_TOOLS` carries the tool's sample (`execute.js:451-454`), not just a label.
    try testing.expect(std.mem.indexOf(u8, object.get("sample").?.string, "codemode tool declaration") != null);
}

test "CM5 tools: the raw name and the identifier call the same tool" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var flaky = Flaky{ .alloc = aa };
    const entries = [_]tools.Entry{mcpEntry("mcp__s__my-tool", "A namespaced tool", &flaky.dispatch, "{\"type\":\"object\"}")};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, "."));
    const code =
        \\const byIdentifier = await tools.mcp__s__my_tool({});
        \\const byName = await tools["mcp__s__my-tool"]({});
        \\return byIdentifier.reason === byName.reason;
    ;
    const verdict = try runScript(&engine, &fixture, &nested, code, null);
    try testing.expectEqual(Drain.done, verdict);
    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    try testing.expect(parsed.value.bool);
    // The identifier is Pi's (`identifier.js:5-12`): a dash is not a member name.
    try testing.expect(fixture.catalogue.findByJsName("mcp__s__my_tool") != null);
    try testing.expectEqualStrings("mcp__s", fixture.catalogue.namespace("mcp__s__my-tool") orelse return error.MissingNamespace);
}

test "CM5 tools: a nested call runs through the loop's policy registry" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "note.txt", "alpha\nbeta\n");
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};
    var deny: DenyAll = .{};

    // The same Pi-profile options, with a policy that refuses everything: a nested call that
    // skipped the loop would read the file and never reach the policy.
    var denied_opts = opts(aa, fixture.reg, &mode, cwd);
    denied_opts.tool_auth = &deny.tool_auth;

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(denied_opts);
    const code =
        \\try {
        \\  await tools.read({ path: "note.txt" });
        \\  return "resolved";
        \\} catch (error) {
        \\  return error.message;
        \\}
    ;
    const verdict = try runScript(&engine, &fixture, &nested, code, null);
    try testing.expectEqual(Drain.done, verdict);

    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    // The loop's refusal, not the raw registry's: the tool never ran.
    try testing.expectEqualStrings("blocked by policy", parsed.value.string);
    try testing.expectEqual(@as(usize, 1), deny.calls);
}

test "CM5 tools: a Promise.allSettled batch runs every call in issue order" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "a.txt", "alpha\n");
    try iog.writeFile(tmp.dir, "b.txt", "bravo\n");
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};

    var engine = try Engine.init(a, .{ .tools_json = fixture.tools_json });
    defer engine.deinit();
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    const code =
        \\const results = await Promise.allSettled([
        \\  tools.read({ path: "a.txt" }),
        \\  tools.read({ path: "b.txt" }),
        \\]);
        \\return results.map(function (result) { return result.status; }).join(",")
        \\  + ":" + results[0].value.indexOf("alpha") + "/" + results[1].value.indexOf("bravo");
    ;
    const verdict = try runScript(&engine, &fixture, &nested, code, null);
    try testing.expectEqual(Drain.done, verdict);
    try testing.expectEqual(@as(usize, 0), engine.pendingCount());

    var parsed = try returnedValue(aa, &engine);
    defer parsed.deinit();
    // Both calls were issued in one job turn and served FIFO; both promises settled, so `allSettled`
    // sees two fulfilments with the right file in each.
    {
        const text = parsed.value.string;
        try testing.expect(std.mem.startsWith(u8, text, "fulfilled,fulfilled:"));
        const tail = text["fulfilled,fulfilled:".len..];
        const slash = std.mem.indexOfScalar(u8, tail, '/') orelse return error.MissingSeparator;
        try testing.expect(tail[0..slash].len != 0 and !std.mem.eql(u8, tail[0..slash], "-1"));
        try testing.expect(!std.mem.eql(u8, tail[slash + 1 ..], "-1"));
    }
}
