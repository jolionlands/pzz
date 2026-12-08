//! CM-2: the codemode engine — Pi's limits, the interrupt handler and the job queue.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.2 (the VM), §1.8 (the limits),
//! §3.3 (the C API surface), §3.5 (the execution model, decision D-5a) and
//! package CM-2. Selected with `zig build test -Dtest-filter=CM2`.
//!
//! Every test here drives `src/core/codemode/engine.zig`, which is the Zig
//! analogue of Pi's `startVm`/`Execution` pair: one runtime and context per
//! script, a deadline, a cancel flag, Pi's 100 000-poll budget, and promise jobs
//! drained one at a time. The scripts are ordinary JavaScript; where a limit is
//! what is under test, the limit is the only thing the test changes.
//!
//! Two rules from the plan shape the assertions:
//!
//! * the tests assert the *text* of an engine failure, not just its kind (CM-2's
//!   acceptance table says so for the OOM case): whether quickjs reports a
//!   condition as a script error or as an escaped exception is the engine's
//!   business, the message the model reads is not;
//! * the leak test measures the engine's own steady state, because pz hands
//!   quickjs-ng the C library allocator: the proof is that 180 create/run/destroy
//!   cycles do not grow `JS_ComputeMemoryUsage`, that no C-side GC object
//!   survives `JS_FreeRuntime` (its `assert(list_empty(&rt->gc_obj_list))` is
//!   compiled in — the vendored C is built `-O2` without `NDEBUG`), and that
//!   `std.testing.allocator` sees no Zig allocation of ours leak.

const std = @import("std");
const codemode = @import("../core/codemode/mod.zig");
const types = @import("../core/codemode/types.zig");

const Engine = codemode.engine.Engine;
const Report = codemode.engine.Report;
const testing = std.testing;

/// A clock the test moves by hand: the deadline must be provable without
/// sleeping (plan CM-2: "without sleeping in the test").
const StepClock = struct {
    clock: codemode.engine.Clock = .{ .vt = &codemode.engine.Clock.Bind(@This(), nowMs).vt },
    values: []const i64,
    reads: usize = 0,

    /// Each read returns the next value and clamps on the last one, so a test can
    /// say "the run starts at t=1000 and the next time anyone looks it is t=2000".
    fn nowMs(self: *@This()) i64 {
        const i = @min(self.reads, self.values.len - 1);
        const value = self.values[i];
        if (self.reads < self.values.len) self.reads += 1;
        return value;
    }
};

/// A cancel source that starts answering `true` after `after` polls — in the
/// executor a `tools.CancelSrc` adapted to the engine's vtable, in the test a
/// counter.
const CancelAfter = struct {
    cancel: codemode.engine.Cancel = .{ .vt = &codemode.engine.Cancel.Bind(@This(), isCanceled).vt },
    after: u32,
    calls: u32 = 0,

    fn isCanceled(self: *@This()) bool {
        self.calls += 1;
        return self.calls > self.after;
    }
};

/// Runs a script to the end. CM-2 has no host half, so a nested call would be a
/// test bug rather than a state to serve.
fn runToEnd(engine: *Engine, code: []const u8) !Report {
    try engine.start(code);
    while (true) {
        switch (engine.drain()) {
            .done, .crashed => return engine.report(),
            .awaiting_call => return error.UnexpectedNestedCall,
        }
    }
}

test "CM2 engine: an infinite loop stops at the interrupt budget" {
    var engine = try Engine.init(testing.allocator, .{ .limits = .{ .interrupt_budget = 1000 } });
    defer engine.deinit();

    const report = try runToEnd(&engine, "while (true) {}");

    try testing.expect(!report.ok);
    const failure = report.failure orelse return error.ExpectedFailure;
    // Pi reports a spent budget as a timeout (`inline.js:24-31`).
    try testing.expectEqual(types.FailureKind.timeout, failure.kind);
    try testing.expectEqualStrings("Execution exceeded its interrupt budget of 1000", failure.message);
    // The handler is what decided, not a script-level throw.
    try testing.expect(engine.interrupt() != null);
    // A stopped engine answers the same thing forever and touches no JS again.
    try testing.expectEqual(codemode.engine.Drain.crashed, engine.drain());
    try testing.expectEqualStrings("Execution exceeded its interrupt budget of 1000", engine.report().failure.?.message);
}

test "CM2 engine: an infinite loop stops at the deadline" {
    var clock = StepClock{ .values = &.{ 1000, 2000 } };
    var engine = try Engine.init(testing.allocator, .{
        .clock = &clock.clock,
        .timeout_ms = 50,
    });
    defer engine.deinit();

    const report = try runToEnd(&engine, "while (true) {}");

    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.timeout, failure.kind);
    try testing.expectEqualStrings("Execution timed out after 50 ms", failure.message);
    // The clock was read once to arm the deadline and once on the first poll.
    try testing.expect(clock.reads >= 2);
}

test "CM2 engine: the deadline also stops a script that awaits between loops" {
    // Every `await` hands control back to the job queue; the drain poll is what
    // notices the deadline there (plan §3.5: poll every `jobs_per_poll` jobs).
    var clock = StepClock{ .values = &.{ 1000, 2000 } };
    var engine = try Engine.init(testing.allocator, .{
        .clock = &clock.clock,
        .timeout_ms = 50,
    });
    defer engine.deinit();

    const report = try runToEnd(&engine, "while (true) { await null; }");

    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.timeout, failure.kind);
    try testing.expectEqualStrings("Execution timed out after 50 ms", failure.message);
}

test "CM2 engine: cancel interrupts at the next poll" {
    var cancel = CancelAfter{ .after = 3 };
    var engine = try Engine.init(testing.allocator, .{ .cancel = &cancel.cancel });
    defer engine.deinit();

    const report = try runToEnd(&engine, "while (true) {}");

    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.aborted, failure.kind);
    try testing.expectEqualStrings("Execution aborted", failure.message);
    // The source flipped on its fourth answer, so the handler asked at least that
    // often before it stopped the script.
    try testing.expect(cancel.calls >= 4);
}

test "CM2 engine: the memory limit throws an uncatchable InternalError" {
    // Pi's heap for a script is 256 MiB (`run.js:21`); the test turns it down to
    // 8 MiB so the failure is quick, and asks for 800 MB of doubles.
    var engine = try Engine.init(testing.allocator, .{ .limits = .{ .memory_bytes = 8 << 20 } });
    defer engine.deinit();

    const report = try runToEnd(&engine,
        \\var swallowed = false;
        \\try { new Array(100000000).fill(0); } catch (e) { swallowed = true; }
        \\return swallowed ? 'swallowed' : 'not-caught';
    );

    try testing.expect(!report.ok);
    const failure = report.failure orelse return error.ExpectedFailure;
    // quickjs marks every InternalError uncatchable, so the script's own
    // try/catch cannot have swallowed it: the run did not return "swallowed".
    try testing.expectEqual(types.FailureKind.script, failure.kind);
    try testing.expectEqualStrings("InternalError", failure.name orelse return error.ExpectedName);
    try testing.expectEqualStrings("out of memory", failure.message);
    const stack = failure.stack orelse return error.ExpectedStack;
    try testing.expect(std.mem.indexOf(u8, stack, "InternalError: out of memory") != null);
}

test "CM2 engine: the stack limit throws a catchable RangeError" {
    // Uncaught: the recursion is stopped by the 256 KiB stack guard (`inline.js:5`,
    // `vm.js:135-137`), not by the native stack blowing up.
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const report = try runToEnd(&engine,
        \\function f() { return f() + 1; }
        \\f();
    );
    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.script, failure.kind);
    try testing.expectEqualStrings("RangeError", failure.name orelse return error.ExpectedName);
    try testing.expect(std.mem.indexOf(u8, failure.message, "call stack") != null);
    const stack = failure.stack orelse return error.ExpectedStack;
    try testing.expect(std.mem.indexOf(u8, stack, "RangeError: Maximum call stack size exceeded") != null);

    // Catchable, unlike the InternalError above: the script sees it and can act
    // on it, which is the whole reason Pi sets a stack limit instead of letting
    // the wasm stack trap.
    var caught = try Engine.init(testing.allocator, .{});
    defer caught.deinit();
    const recovered = try runToEnd(&caught,
        \\var depth = 0;
        \\function f() { depth += 1; return f() + 1; }
        \\try { f(); } catch (e) { return e.name; }
        \\return 'not-caught';
    );
    try testing.expect(recovered.ok);
    try testing.expectEqualStrings("\"RangeError\"", recovered.value_json.?);
}

test "CM2 engine: an awaited promise resolves through the job queue" {
    // `JS_IsJobPending`/`JS_ExecutePendingJob`, one job at a time: the two awaits
    // only complete because the engine drains the queue after `run` returned.
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const report = try runToEnd(&engine,
        \\var n = 0;
        \\await null;
        \\n += 1;
        \\await Promise.resolve(41);
        \\n += 1;
        \\return n;
    );
    try testing.expect(report.ok);
    try testing.expectEqualStrings("2", report.value_json.?);

    // Jobs run in the order they were queued, and only while the queue is not
    // empty: the `.then` callback queued before the first await runs first.
    var ordered = try Engine.init(testing.allocator, .{});
    defer ordered.deinit();
    const order = try runToEnd(&ordered,
        \\var seen = [];
        \\Promise.resolve().then(function () { seen.push('a'); });
        \\await null;
        \\seen.push('b');
        \\await null;
        \\seen.push('c');
        \\return seen.join('');
    );
    try testing.expect(order.ok);
    try testing.expectEqualStrings("\"abc\"", order.value_json.?);
}

test "CM2 engine: a script returns its value" {
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const report = try runToEnd(&engine, "return 2;");
    try testing.expect(report.ok);
    try testing.expectEqualStrings("2", report.value_json.?);
    try testing.expect(report.failure == null);
}

test "CM2 engine: an exception carries its message" {
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const report = try runToEnd(&engine, "throw new Error('boom');");

    try testing.expect(!report.ok);
    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.script, failure.kind);
    try testing.expectEqualStrings("Error", failure.name orelse return error.ExpectedName);
    try testing.expectEqualStrings("boom", failure.message);
    // Pi's `errorText` (`prelude:159-179`): quickjs stacks are frames only, so the
    // report prefixes `Name: message` and keeps the frames — including the
    // wrapper's filename, which is why the wrapper shares its first line.
    const stack = failure.stack orelse return error.ExpectedStack;
    try testing.expect(std.mem.indexOf(u8, stack, "Error: boom") != null);
    try testing.expect(std.mem.indexOf(u8, stack, "codemode.js") != null);
}

test "CM2 engine: a syntax error is a script failure, not an engine crash" {
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    const report = try runToEnd(&engine, "var = ;");

    try testing.expect(!report.ok);
    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.script, failure.kind);
    try testing.expectEqualStrings("SyntaxError", failure.name orelse return error.ExpectedName);
    try testing.expect(failure.stack.?.len > 0);
}

test "CM2 engine: a script that waits on nothing fails as stalled" {
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // Pi's `stalled()` (`prelude:506-518`): the queue is empty, no tool call is
    // pending, and timers do not exist here.
    const report = try runToEnd(&engine, "await new Promise(function () {});");

    try testing.expect(!report.ok);
    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.script, failure.kind);
    try testing.expectEqualStrings("Error", failure.name orelse return error.ExpectedName);
    try testing.expectEqualStrings(
        "The script is waiting on a promise that can never settle: no tool call is pending, and timers do not exist here.",
        failure.message,
    );
    // The prelude sends no frames for a stall, so the report falls back to
    // `Name: message` (CM-4's `formatError`).
    try testing.expect(failure.stack == null);
}

test "CM2 engine: the engine cannot reach the host" {
    var engine = try Engine.init(testing.allocator, .{});
    defer engine.deinit();

    // The sandbox has one capability: the tool table (hard rule 3). No module
    // loader, no quickjs-libc, no `bridge` handle for the script.
    const report = try runToEnd(&engine,
        \\var names = ['process', 'fetch', 'require', 'print', 'os', 'std', 'setTimeout', 'bridge', 'evalScript'];
        \\var kinds = [];
        \\for (var i = 0; i < names.length; i++) kinds.push(names[i] + '=' + typeof globalThis[names[i]]);
        \\return kinds.join(',');
    );
    try testing.expect(report.ok);
    try testing.expectEqualStrings(
        "\"process=undefined,fetch=undefined,require=undefined,print=undefined,os=undefined,std=undefined,setTimeout=undefined,bridge=undefined,evalScript=undefined\"",
        report.value_json.?,
    );
}

test "CM2 engine: a bridge payload this host cannot serve is a sandbox failure" {
    // CM-5 queued `call`, CM-6 queues `global` and records `output`; a kind outside Pi's protocol is
    // still a sandbox failure, because the host would otherwise lose a message (hard rule 5). The
    // stub prelude is the only way to reach the bridge from a test.
    const bogus_out =
        \\(function (bridge) {
        \\  return {
        \\    settle: function () {},
        \\    run: function () { bridge('bogus', '1', 'x'); },
        \\    stalled: function () { return false; }
        \\  };
        \\})
    ;
    var engine = try Engine.init(testing.allocator, .{ .prelude_source = bogus_out });
    defer engine.deinit();
    const report = try runToEnd(&engine, "return 1;");
    const failure = report.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.sandbox, failure.kind);
    try testing.expect(std.mem.startsWith(u8, failure.message, "Sandbox bridge broken: "));

    // A `call` is CM-5's half: it is queued for the host instead of failing, and
    // `pending()` hands it over until `settle` answers it.
    const calls_out =
        \\(function (bridge) {
        \\  return {
        \\    settle: function () {},
        \\    run: function () { bridge('call', '7', 'bash', '{"command":"x"}'); },
        \\    stalled: function () { return false; }
        \\  };
        \\})
    ;
    var host = try Engine.init(testing.allocator, .{ .prelude_source = calls_out });
    defer host.deinit();
    try host.start("return 1;");
    try testing.expectEqual(codemode.engine.Drain.awaiting_call, host.drain());
    const call = host.pending() orelse return error.ExpectedPendingCall;
    try testing.expectEqual(@as(usize, 1), host.pendingCount());
    try testing.expectEqual(@as(f64, 7), call.id);
    try testing.expectEqualStrings("bash", call.name);
    try testing.expectEqualStrings("{\"command\":\"x\"}", call.args_json.?);
    try host.settle(call.id, true, "\"ok\"", null);
    try testing.expect(host.pending() == null);

    // A `done` payload that is not JSON is broken too: never trust a value that
    // came out of the VM.
    const bad_json =
        \\(function (bridge) {
        \\  return {
        \\    settle: function () {},
        \\    run: function () { bridge('done', 'true', 'not json'); },
        \\    stalled: function () { return false; }
        \\  };
        \\})
    ;
    var broken = try Engine.init(testing.allocator, .{ .prelude_source = bad_json });
    defer broken.deinit();
    const bad = try runToEnd(&broken, "return 1;");
    const bad_failure = bad.failure orelse return error.ExpectedFailure;
    try testing.expectEqual(types.FailureKind.sandbox, bad_failure.kind);
    try testing.expect(std.mem.indexOf(u8, bad_failure.message, "Sandbox bridge broken") != null);
}

test "CM2 engine: teardown leaks nothing" {
    // pz gives quickjs-ng the C library allocator (`JS_NewRuntime`, not
    // `JS_NewRuntime2`), so the observable proof is threefold: the engine's own
    // accounting at the same point of identical cycles, the runtime's GC-leak
    // assertion (which a Debug build keeps compiled in), and
    // `std.testing.allocator` for every allocation this file makes.
    const iterations = 60;
    var baseline: codemode.qjs.JSMemoryUsage = undefined;
    var last: codemode.qjs.JSMemoryUsage = undefined;

    for (0..iterations) |i| {
        // 1. a successful run: the `done` payload, the API handles and the
        //    returned value all have to be freed.
        var engine = try Engine.init(testing.allocator, .{});
        const report = try runToEnd(&engine, "return 1 + 1;");
        try testing.expect(report.ok);
        codemode.qjs.JS_ComputeMemoryUsage(engine.rt, &last);
        if (i == 1) baseline = last;
        engine.deinit();

        // 2. an interrupted run: a pending uncatchable exception and a job queue
        //    that still holds the script's promise chain.
        var stopped = try Engine.init(testing.allocator, .{ .limits = .{ .interrupt_budget = 50 } });
        const crashed = try runToEnd(&stopped, "while (true) {}");
        try testing.expect(!crashed.ok);
        stopped.deinit();

        // 3. an escaped exception: the failure's message, name and stack.
        var thrown = try Engine.init(testing.allocator, .{});
        const failed = try runToEnd(&thrown, "throw new RangeError('byebye');");
        try testing.expect(!failed.ok);
        thrown.deinit();
    }

    try testing.expectEqual(baseline.malloc_count, last.malloc_count);
    try testing.expectEqual(baseline.memory_used_size, last.memory_used_size);
    try testing.expectEqual(baseline.memory_used_count, last.memory_used_count);
    // A runtime, a context and the evaluated prelude are a few hundred live
    // allocations; a per-cycle leak would be tens of thousands by now.
    try testing.expect(last.malloc_count > 0);
}
