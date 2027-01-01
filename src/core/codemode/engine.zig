//! CM-2: the codemode engine — one QuickJS runtime and context per script, with
//! Pi's limits, the interrupt handler and the job queue.
//!
//! Pi source: `.pi-ref/1.4.0/pi-codemode/dist/runtime/vm.js` (`startVm` :122-292)
//! and `.pi-ref/1.4.0/pi-codemode/dist/runtime/inline.js` (the interrupt budget
//! :3-31). Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.2, §1.8, §3.3-§3.5 and
//! package CM-2.
//!
//! What this file owns, in Pi's order:
//!
//! * **creation and limits** (`vm.js:132-141`). One runtime, one context, Pi's
//!    256 MiB heap and 256 KiB native stack (`run.js:21`, `inline.js:5`). The
//!    stack limit is not a nicety: without it deep recursion overflows the
//!    native stack and the process dies instead of throwing a catchable
//!    `RangeError` (`vm.js:135-137`).
//! * **the prelude source and its caps** (CM-6): `prelude.js` is Pi 1.4.0's
//!    prelude verbatim, with `__CM_MAX_*__` tokens for the four caps Pi
//!    interpolates; `init` substitutes `Options.caps` so a test can run with
//!    Pi's defaults or with small ones (plan §R7).
//! * **the interrupt handler** (`JS_SetInterruptHandler`, `inline.js:24-31`).
//!    It is armed from the moment the runtime exists, so *every* `JS_Eval`,
//!    `JS_Call` and `JS_ExecutePendingJob` runs under it (plan hard rule 4). It
//!    counts polls against Pi's 100 000-poll budget, asks the caller's cancel
//!    source, and compares the clock with the deadline — reading the clock at
//!    most every 256 polls and allocating nothing at all (plan §3.5).
//! * **the job queue** (`vm.js:197-211`). Jobs run one at a time — `JS_IsJobPending`
//!    then a single `JS_ExecutePendingJob` — so the handler sees every job
//!    boundary and is polled between them (`jobs_per_poll`).
//! * **the prelude call and the `done` report** (`vm.js:258-286`, `:237-253`).
//!    The prelude is evaluated once, called with the bridge and the three JSON
//!    documents, and returns `{settle, run, stalled}`; the script is wrapped as
//!    `(async (tools, console) => { … })` so reported line numbers match the
//!    script as written.
//! * **the bridge's four kinds** (`vm.js:214-256`): `call`/`global` queue a
//!    nested request (CM-5/CM-6), `output` records one item in `output` (CM-6),
//!    and `done` carries the value — or the error — plus, on success, the
//!    `store()` writes as JSON (CM-6; CM-4's store decodes them).
//! * **exception capture into pz errors**, with the message and the stack. A
//!    throw inside the script is reported by the prelude through
//!    `bridge("done", false, {name, message, stack})`; anything that escapes
//!    the script — a syntax error, an uncatchable `InternalError` such as OOM or
//!    an interrupt, a broken bridge payload — lands here as a pending JS
//!    exception and is turned into a `types.Failure` with the same three fields.
//! * **clean teardown.** Every JSValue this file holds is freed before the
//!    context, the context before the runtime, and a pending exception is taken
//!    so `JS_FreeRuntime`'s `assert(list_empty(&rt->gc_obj_list))` holds. The
//!    CM-2 test runs 60 create/run/drain/destroy cycles of three shapes (a clean
//!    run, an interrupted run with a live job queue, an escaped exception) and
//!    checks both the runtime's GC-leak assertion and `std.testing.allocator`.
//!
//! Decision D-5a (plan §3.5): there is no sandbox thread. The engine runs on the
//! loop thread and the interrupt handler is the only preemption point. An engine
//! therefore must not be moved after `start` — `start` hands the C side `self`,
//! which is what the bridge and the interrupt handler use to find their state.
//!
//! What is deliberately *not* here: the `tools` proxy and the call records
//! (CM-5), the output items and the globals (CM-6), the executor's result
//! assembly (CM-7). They sit on top of this API and need no change to it: the
//! prelude's `settle` is already exposed, and the bridge's other kinds fail
//! loudly (a `sandbox` failure) until a host is there to serve them.

const std = @import("std");
const qjs = @import("qjs.zig");
const types = @import("types.zig");

/// Pi's limits, in the one place they are written down (plan §1.8): the heap
/// `run.js:21` gives a script, the native stack `inline.js:5` gives it, the
/// interrupt budget `inline.js:3,24-31` cuts a runaway off with, and the number
/// of jobs `vm.js:118` runs between two polls.
pub const Limits = struct {
    memory_bytes: usize = 256 << 20,
    max_stack_bytes: usize = 256 << 10,
    interrupt_budget: u32 = 100_000,
    jobs_per_poll: u32 = 50,
};

/// The caps the prelude enforces, as Pi writes them (`prelude-source.js:34-43`). Pi interpolates
/// these into its prelude source; pz substitutes them into `prelude.js` at `init`, so the same
/// source runs with Pi's defaults or with the small values a test injects (plan §R7). The two store
/// caps are counted in `key + JSON` characters and the two output caps across `text()`, `image()`
/// and `console.*`.
pub const Caps = struct {
    /// `MAX_STORE_VALUE_CHARS` (`prelude:34`).
    store_value_chars: usize = 256 * 1024,
    /// `MAX_STORE_TOTAL_CHARS` (`prelude:35`).
    store_total_chars: usize = 1024 * 1024,
    /// `MAX_OUTPUT_CHARS` (`prelude:42`): characters of text and base64 image data.
    output_chars: usize = 16 * 1024 * 1024,
    /// `MAX_OUTPUT_ITEMS` (`prelude:43`).
    output_items: usize = 100_000,

    /// The four values in `cap_tokens` order, so the substitution cannot pair a token with the
    /// wrong cap.
    fn values(self: Caps) [cap_tokens.len]usize {
        return .{ self.store_value_chars, self.store_total_chars, self.output_chars, self.output_items };
    }
};

/// The placeholders `prelude.js` carries where Pi interpolates its caps, in `Caps.values` order.
const cap_tokens = [4][]const u8{
    "__CM_MAX_STORE_VALUE_CHARS__",
    "__CM_MAX_STORE_TOTAL_CHARS__",
    "__CM_MAX_OUTPUT_CHARS__",
    "__CM_MAX_OUTPUT_ITEMS__",
};

/// The clock the deadline is measured with. Same vtable shape as `loop.TimeSrc`
/// so the executor can adapt one to the other without a new concept, and so a
/// test can move time without sleeping.
pub const Clock = struct {
    vt: *const Vt,

    pub const Vt = struct {
        now_ms: *const fn (self: *Clock) i64,
    };

    pub fn nowMs(self: *Clock) i64 {
        return self.vt.now_ms(self);
    }

    pub fn Bind(comptime T: type, comptime method: fn (*T) i64) type {
        return struct {
            pub const vt = Vt{
                .now_ms = nowMsFn,
            };
            fn nowMsFn(clk: *Clock) i64 {
                const self: *T = @fieldParentPtr("clock", clk);
                return method(self);
            }
        };
    }
};

/// The cancellation source the interrupt handler polls. Same vtable shape as
/// `tools.CancelSrc` (`src/core/tools.zig:93`), which is what a tool call carries;
/// this module cannot import that file — the codemode module is rooted at its own
/// directory (and the engine should not depend on the tool layer) — so the
/// executor adapts one to the other with a two-field wrapper. A cancelled run
/// ends as `FailureKind.aborted` with Pi's `Execution aborted` (`execution.js:142-154`).
pub const Cancel = struct {
    vt: *const Vt,

    pub const Vt = struct {
        is_canceled: *const fn (self: *Cancel) bool,
    };

    pub fn isCanceled(self: *Cancel) bool {
        return self.vt.is_canceled(self);
    }

    pub fn Bind(comptime T: type, comptime method: fn (*T) bool) type {
        return struct {
            pub const vt = Vt{
                .is_canceled = isCanceledFn,
            };
            fn isCanceledFn(cancel: *Cancel) bool {
                const self: *T = @fieldParentPtr("cancel", cancel);
                return method(self);
            }
        };
    }
};

pub const Options = struct {
    limits: Limits = .{},
    /// The prelude's store and output caps (CM-6). Pi's defaults unless a test injects smaller ones.
    caps: Caps = .{},
    /// Injected clock; only a finite `timeout_ms` reads it.
    clock: ?*Clock = null,
    /// The caller's cancellation flag, polled every poll.
    cancel: ?*Cancel = null,
    /// `// @options: {"timeout_ms": n}`. **Null means no deadline**: Pi's default
    /// is none, never 300 s (plan finding F4 over `run.js:483`). The interrupt
    /// budget is the runaway guard; this is the wall clock the model asked for.
    timeout_ms: ?u64 = null,
    /// `JSON.stringify(tools)` for the prelude (`vm.js:258`). CM-5 fills it.
    tools_json: []const u8 = "[]",
    /// `JSON.stringify(globals)` for the prelude (`vm.js:258`): `{name, spread}` per global, the
    /// discovery globals CM-6 registers by default. CM-6 fills it.
    globals_json: []const u8 = "[]",
    /// `JSON.stringify(store)` for the prelude (`vm.js:258`). CM-4's store fills it.
    store_json: []const u8 = "{}",
    /// A test's prelude, instead of the embedded one. The `__CM_MAX_*__` substitution is not
    /// applied to it: a stub is the test's own source.
    prelude_source: ?[:0]const u8 = null,
};

/// What `drain` found. `.done` means the VM reported a finished run — success or
/// a script error, see `report`; `.crashed` means something escaped the script
/// (a syntax error, an uncatchable InternalError, an interrupt, a broken bridge)
/// and the engine stopped the run; `.awaiting_call` means the queue is empty and
/// the prelude is waiting for the host to `settle` a nested call (CM-5).
pub const Drain = enum { done, awaiting_call, crashed };

/// One run's outcome, borrowed from the engine: the returned value as JSON text
/// (`null` when the script returned `undefined`), the `store()` writes a successful
/// run reported as JSON text (`"[]"` when it wrote nothing, null when the run failed
/// before reporting writes), and the failure when it did not finish cleanly.
/// Everything stays valid until `deinit`.
pub const Report = struct {
    ok: bool = false,
    value_json: ?[]const u8 = null,
    writes_json: ?[]const u8 = null,
    failure: ?types.Failure = null,
};

/// Why the interrupt handler cut the run off. Fixed size and allocation-free:
/// the handler runs inside the VM and turns into a `types.Failure` only after
/// the engine has the context back.
const Stop = enum { timeout, aborted, budget };

const State = enum { idle, running, done, crashed };

pub const Engine = struct {
    alloc: std.mem.Allocator,
    rt: *qjs.JSRuntime,
    ctx: *qjs.JSContext,
    limits: Limits,
    caps: Caps,
    clock: ?*Clock,
    cancel: ?*Cancel,
    timeout_ms: ?u64,
    /// `start()` arms this from the injected clock; `null` when no timeout was asked for.
    deadline_ms: ?i64 = null,
    /// Handler invocations since `start`: one poll is `JS_INTERRUPT_COUNTER_INIT`
    /// bytecode instructions, so this is a cheap proxy for "how much work".
    polls: u32 = 0,
    /// Sticky: once the handler decided, every later poll agrees.
    stop: ?Stop = null,
    api: Api,
    state: State = .idle,
    done: ?Done = null,
    failure: ?types.Failure = null,
    /// Set when a bridge payload could not be served or parsed: the run stops
    /// before another job runs, because the conversation with the prelude is no
    /// longer trustworthy (hard rule 5).
    broken: bool = false,
    /// The nested calls the prelude issued and the host has not answered yet, in
    /// issue order. Pi keeps the same map in `Execution.pending`
    /// (`execution.js:203,318-330`); `settle` removes one, and the executor reads
    /// the head with `pending`. A call still queued when the run ends was never
    /// answered, which is how the executor records it cancelled.
    calls: std.ArrayList(types.HostCall) = .empty,
    /// The output items the prelude reported through `bridge("output", …)`
    /// (`vm.js:227-235`), in the order the script produced them. CM-4's renderer
    /// consumes them; the strings are this engine's.
    output: std.ArrayList(types.Item) = .empty,

    const Api = struct {
        run: qjs.JSValue,
        settle: qjs.JSValue,
        stalled: qjs.JSValue,
    };

    const Done = struct {
        ok: bool,
        /// Owned JSON text of the returned value; null for `undefined`.
        value_json: ?[]u8,
        /// Owned JSON text of the `store()` writes (`[[key, json], [key]]`); `"[]"`
        /// when the script wrote nothing. A failed run reports no writes.
        writes_json: ?[]u8 = null,
    };

    /// Creates the runtime and context, applies Pi's limits, arms the interrupt
    /// handler and loads the prelude. Fails only when the engine cannot exist:
    /// a prelude that does not evaluate is a build bug, not a script failure.
    ///
    /// A finite `timeout_ms` needs a `clock`: the engine never reads a system
    /// clock of its own (Pi's host owns the deadline, `execution.js:142-146`, and
    /// pz's already has one in `loop.TimeSrc`), so asking for a deadline without
    /// one is a caller bug rather than a silently undeadlined script.
    pub fn init(alloc: std.mem.Allocator, opts: Options) !Engine {
        if (opts.timeout_ms != null and opts.clock == null) return error.ClockRequired;
        const rt = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer qjs.JS_FreeRuntime(rt);
        qjs.JS_SetMemoryLimit(rt, opts.limits.memory_bytes);
        qjs.JS_SetMaxStackSize(rt, opts.limits.max_stack_bytes);
        qjs.JS_UpdateStackTop(rt);
        // Armed before anything can run JS (hard rule 4). The engine pointer is
        // only bound in `start`, because `init` returns the struct by value —
        // until then the handler has no state to consult and answers "carry on".
        qjs.JS_SetInterruptHandler(rt, interruptThunk, null);

        const ctx = qjs.JS_NewContext(rt) orelse return error.OutOfMemory;
        errdefer qjs.JS_FreeContext(ctx);

        var self = Engine{
            .alloc = alloc,
            .rt = rt,
            .ctx = ctx,
            .limits = opts.limits,
            .caps = opts.caps,
            .clock = opts.clock,
            .cancel = opts.cancel,
            .timeout_ms = opts.timeout_ms,
            .api = .{ .run = qjs.JS_UNDEFINED, .settle = qjs.JS_UNDEFINED, .stalled = qjs.JS_UNDEFINED },
        };
        self.loadPrelude(opts) catch |err| {
            self.freeApi();
            return err;
        };
        return self;
    }

    /// Frees everything this file holds and then the context and the runtime.
    /// Callers run it exactly once (an `errdefer` around the whole engine's
    /// lifetime, not around `init`).
    pub fn deinit(self: *Engine) void {
        self.freeApi();
        if (self.done) |done| {
            if (done.value_json) |value| self.alloc.free(value);
            if (done.writes_json) |writes| self.alloc.free(writes);
            self.done = null;
        }
        if (self.failure) |failure| self.freeFailure(failure);
        self.failure = null;
        for (self.calls.items) |call| self.freeCall(call);
        self.calls.deinit(self.alloc);
        self.calls = .empty;
        for (self.output.items) |item| self.freeItem(item);
        self.output.deinit(self.alloc);
        self.output = .empty;
        // Nothing may be pending when the runtime goes: `JS_FreeRuntime` frees
        // the current exception itself, but taking it here keeps the context's
        // own accounting honest and makes the leak assertion a real check.
        qjs.releaseException(self.ctx);
        qjs.JS_FreeContext(self.ctx);
        qjs.JS_FreeRuntime(self.rt);
    }

    /// Evaluates the script wrapper and hands it to the prelude's `run`.
    ///
    /// After this returns, the engine is `.running` and the caller's loop is
    /// `drain` / `settle` until `drain` says `.done` or `.crashed`. A failure to
    /// start is *not* an error: a syntax error is the run's result, and
    /// `report` says so.
    pub fn start(self: *Engine, code: []const u8) !void {
        if (self.state != .idle) return error.AlreadyStarted;

        // From here on the engine must not move: the C side holds `self`.
        qjs.JS_SetContextOpaque(self.ctx, self);
        qjs.JS_SetInterruptHandler(self.rt, interruptThunk, self);
        // Re-baseline the stack guard where the script will actually run, so the
        // 256 KiB are spent by the script and not by the host frames above it.
        qjs.JS_UpdateStackTop(self.rt);
        self.polls = 0;
        self.stop = null;
        self.deadline_ms = if (self.timeout_ms) |ms|
            self.nowMs() + @as(i64, @intCast(@min(ms, @as(u64, std.math.maxInt(i32)))))
        else
            null;
        self.state = .running;

        // Pi's wrapper (`vm.js:274`): the prefix shares the first line so the
        // line numbers the stack reports match the script as written. `JS_Eval`
        // wants the source NUL-terminated at `input_len`.
        const prefix = "(async (tools, console) => {";
        const suffix = "\n})";
        const src = try self.alloc.allocSentinel(u8, prefix.len + code.len + suffix.len, 0);
        defer self.alloc.free(src);
        @memcpy(src[0..prefix.len], prefix);
        @memcpy(src[prefix.len .. prefix.len + code.len], code);
        @memcpy(src[prefix.len + code.len ..], suffix);

        const fn_val = qjs.JS_Eval(self.ctx, src.ptr, src.len, "codemode.js", qjs.JS_EVAL_TYPE_GLOBAL);
        if (qjs.isException(fn_val)) {
            self.crashFromException(self.ctx);
            return;
        }
        defer qjs.JS_FreeValue(self.ctx, fn_val);

        const argv = [1]qjs.JSValueConst{fn_val};
        const result = qjs.JS_Call(self.ctx, self.api.run, qjs.JS_UNDEFINED, 1, &argv);
        if (qjs.isException(result)) {
            self.crashFromException(self.ctx);
            return;
        }
        // `run` reports through the bridge, never through this promise.
        qjs.JS_FreeValue(self.ctx, result);
        if (self.broken) self.state = .crashed;
    }

    /// Runs the queued promise jobs one at a time and returns what the run is
    /// doing. Calling it again after `.done` or `.crashed` answers the same
    /// thing and touches no JS; calling it on an engine that never started
    /// answers `.done` (there is nothing to drain).
    pub fn drain(self: *Engine) Drain {
        switch (self.state) {
            .done => return .done,
            .crashed => return .crashed,
            .idle => return .done,
            .running => {},
        }

        var jobs_since_poll: u32 = 0;
        while (true) {
            // A stop set by the handler (or by a full budget) ends the run before
            // any more JS runs: the context is in an interrupted state. A broken
            // bridge payload ends it too: the prelude and the host no longer
            // agree on what is being reported.
            if (self.stop != null) {
                self.crashFromStop();
                return .crashed;
            }
            if (self.broken) {
                self.state = .crashed;
                return .crashed;
            }
            if (self.done != null) {
                self.state = .done;
                return .done;
            }
            if (!qjs.JS_IsJobPending(self.rt)) break;

            var job_ctx: ?*qjs.JSContext = null;
            const ran = qjs.JS_ExecutePendingJob(self.rt, &job_ctx);
            if (ran < 0) {
                // The job threw with nothing to catch it: an uncatchable
                // InternalError (interrupt, OOM), or the prelude itself failed.
                self.crashFromException(job_ctx orelse self.ctx);
                return .crashed;
            }
            if (ran == 0) break;

            // `vm.js:197-211`: one job at a time, and a poll every
            // `jobs_per_poll` so a queue of very short jobs cannot outrun the
            // handler's own 10 000-instruction interval.
            jobs_since_poll += 1;
            if (jobs_since_poll >= self.limits.jobs_per_poll) {
                jobs_since_poll = 0;
                if (self.poll()) {
                    self.crashFromStop();
                    return .crashed;
                }
            }
        }

        if (self.done != null) {
            self.state = .done;
            return .done;
        }
        if (self.stop != null) {
            self.crashFromStop();
            return .crashed;
        }
        if (self.broken) {
            self.state = .crashed;
            return .crashed;
        }

        // The queue is empty and nothing was reported: either a nested call is
        // outstanding (CM-5 settles it and drains again) or the script is
        // waiting on a promise nothing can settle. `stalled()` decides, and it
        // reports the failure itself (`prelude:506-518`).
        const stalled = self.callStalled();
        if (self.done != null) {
            self.state = .done;
            return .done;
        }
        if (self.stop != null) {
            self.crashFromStop();
            return .crashed;
        }
        if (self.broken) {
            self.state = .crashed;
            return .crashed;
        }
        _ = stalled;
        return .awaiting_call;
    }

    /// Settles one nested call the prelude is waiting on: resolve it with the
    /// tool result's JSON text, or reject it with the error text and the extra
    /// properties Pi copies onto the rejection (`prelude:455-480`). The call
    /// leaves the queue here, exactly as the prelude deletes its own entry.
    pub fn settle(
        self: *Engine,
        id: f64,
        ok: bool,
        payload: ?[]const u8,
        props: ?[]const u8,
    ) !void {
        if (self.state != .running) return error.NotRunning;
        self.takeCall(id);
        var argv: [4]qjs.JSValueConst = undefined;
        argv[0] = qjs.JS_NewNumber(self.ctx, id);
        defer qjs.JS_FreeValue(self.ctx, argv[0]);
        if (qjs.isException(argv[0])) {
            qjs.releaseException(self.ctx);
            return error.OutOfMemory;
        }
        argv[1] = if (ok) qjs.JS_TRUE else qjs.JS_FALSE;
        argv[2] = try self.newStringOrUndefined(payload);
        defer qjs.JS_FreeValue(self.ctx, argv[2]);
        argv[3] = try self.newStringOrUndefined(props);
        defer qjs.JS_FreeValue(self.ctx, argv[3]);

        const result = qjs.JS_Call(self.ctx, self.api.settle, qjs.JS_UNDEFINED, 4, &argv);
        if (qjs.isException(result)) {
            self.crashFromException(self.ctx);
            return error.JSException;
        }
        qjs.JS_FreeValue(self.ctx, result);
    }

    /// The failure the run ended with, borrowed from the engine: `.timeout` when
    /// the interrupt handler cut it off (a deadline, or Pi's spent poll budget —
    /// Pi reports a spent budget as a timeout), `.aborted` for the caller's
    /// cancel flag, `.script` for a throw, `.sandbox` for a broken bridge.
    pub fn interrupt(self: *Engine) ?types.Failure {
        return self.failure;
    }

    /// The FIFO head of the nested calls the host still owes an answer, or null
    /// when none is outstanding (`vm.js`'s `call` messages; CM-5 serves them and
    /// calls `settle`). The slice and its strings belong to the engine.
    pub fn pending(self: *Engine) ?types.HostCall {
        if (self.calls.items.len == 0) return null;
        return self.calls.items[0];
    }

    /// How many nested calls are still unanswered. A run that ended with calls
    /// queued never answered them, which the executor reports as `cancelled`
    /// (`execution.js:337-349`).
    pub fn pendingCount(self: *const Engine) usize {
        return self.calls.items.len;
    }

    /// The output items the script produced, in order: `text()`, `console.*` and
    /// `image()` (`vm.js:227-235`). Borrowed from the engine.
    pub fn outputItems(self: *const Engine) []const types.Item {
        return self.output.items;
    }

    /// How many output items the script produced. A run at the item cap fails in
    /// the prelude, so this never exceeds `caps.output_items`.
    pub fn outputCount(self: *const Engine) usize {
        return self.output.items.len;
    }

    /// Polls the interrupt conditions once outside JS: the poll budget, the
    /// caller's cancel flag and the deadline. The executor runs it after a nested
    /// call returns, so a cancel or a deadline that arrived while a tool was
    /// running ends the run at the next opportunity instead of waiting for more
    /// bytecode — Pi's `finish()` gives the first terminal event the verdict
    /// (`execution.js:142-154`). Unlike a plain poll it always reads the clock,
    /// because one read per nested call is nothing and a missed deadline is a
    /// stuck script.
    pub fn checkStop(self: *Engine) void {
        if (self.state != .running) return;
        _ = self.decideStop(true);
    }

    /// Whether the interrupt handler already decided to stop: a cancel, a
    /// deadline, a spent budget or an escaped exception. Cheap — it reads no clock.
    pub fn stopSet(self: *const Engine) bool {
        return self.stop != null;
    }

    /// Whether the run has stopped or its deadline has passed. A nested call's
    /// cancel source asks this, so a tool that is already running stops when the
    /// script's deadline does.
    pub fn stopped(self: *Engine) bool {
        if (self.stop != null) return true;
        if (self.state != .running) return false;
        return self.expired();
    }

    /// Whether `// @options: {"timeout_ms": n}` has passed. Reads the clock once;
    /// a run with no deadline (Pi's default, finding F4) is never expired.
    pub fn expired(self: *Engine) bool {
        const deadline = self.deadline_ms orelse return false;
        return self.nowMs() >= deadline;
    }

    /// The run's outcome. `ok` is the VM's `done`, so a script error is a
    /// finished run with `ok == false` and `failure.kind == .script`.
    pub fn report(self: *const Engine) Report {
        return .{
            .ok = if (self.done) |done| done.ok else false,
            .value_json = if (self.done) |done| done.value_json else null,
            .writes_json = if (self.done) |done| done.writes_json else null,
            .failure = self.failure,
        };
    }

    // -----------------------------------------------------------------------
    // The interrupt handler (plan §3.5)
    // -----------------------------------------------------------------------

    /// `JSInterruptHandler`: a non-zero answer makes quickjs throw an uncatchable
    /// `InternalError: interrupted` (`quickjs.c:8659-8666`). Called every 10 000
    /// bytecode instructions, so everything here has to be cheap and
    /// allocation-free.
    fn interruptThunk(_: ?*qjs.JSContext, handler_state: ?*anyopaque) callconv(.c) c_int {
        const ptr = handler_state orelse return 0;
        const self: *Engine = @ptrCast(@alignCast(ptr));
        return if (self.poll()) 1 else 0;
    }

    /// One poll: budget, then cancellation, then the deadline. The clock is read
    /// on the first poll and then at most every 256 polls, because it is the only
    /// step that can reach a syscall (plan §3.5).
    fn poll(self: *Engine) bool {
        return self.decideStop(self.polls % 256 == 0);
    }

    /// The three conditions in one place — the poll budget, the caller's cancel
    /// flag and the deadline — because both the interrupt handler (`poll`) and the
    /// executor (`checkStop`) have to decide the same way. `read_clock` is false
    /// for a poll that is not due a clock read.
    fn decideStop(self: *Engine, read_clock: bool) bool {
        if (self.stop != null) return true;
        self.polls += 1;
        if (self.polls > self.limits.interrupt_budget) {
            self.stop = .budget;
            return true;
        }
        if (self.cancel) |cancel| {
            if (cancel.isCanceled()) {
                self.stop = .aborted;
                return true;
            }
        }
        if (self.deadline_ms) |deadline| {
            if (read_clock and self.nowMs() >= deadline) {
                self.stop = .timeout;
                return true;
            }
        }
        return false;
    }

    fn nowMs(self: *Engine) i64 {
        // `init` refuses a deadline without a clock, so a deadline implies one.
        const clock = self.clock orelse return 0;
        return clock.nowMs();
    }

    // -----------------------------------------------------------------------
    // The prelude
    // -----------------------------------------------------------------------

    /// Evaluates the prelude, calls it with the bridge and the three JSON
    /// documents, and keeps the `{settle, run, stalled}` functions (`vm.js:258`).
    fn loadPrelude(self: *Engine, opts: Options) !void {
        const source = try self.preludeSource(opts);
        defer self.alloc.free(source);
        const prelude = qjs.JS_Eval(self.ctx, source.ptr, source.len, "codemode-prelude.js", qjs.JS_EVAL_TYPE_GLOBAL);
        if (qjs.isException(prelude)) {
            qjs.releaseException(self.ctx);
            return error.PreludeFailed;
        }
        defer qjs.JS_FreeValue(self.ctx, prelude);
        if (!qjs.isObject(prelude)) return error.PreludeFailed;

        const bridge = qjs.JS_NewCFunction2(self.ctx, bridgeThunk, "bridge", 4, qjs.JS_CFUNC_generic, 0);
        if (qjs.isException(bridge)) {
            qjs.releaseException(self.ctx);
            return error.OutOfMemory;
        }
        defer qjs.JS_FreeValue(self.ctx, bridge);

        var argv: [4]qjs.JSValueConst = undefined;
        argv[0] = bridge;
        argv[1] = qjs.JS_NewStringLen(self.ctx, opts.tools_json.ptr, opts.tools_json.len);
        defer qjs.JS_FreeValue(self.ctx, argv[1]);
        argv[2] = qjs.JS_NewStringLen(self.ctx, opts.globals_json.ptr, opts.globals_json.len);
        defer qjs.JS_FreeValue(self.ctx, argv[2]);
        argv[3] = qjs.JS_NewStringLen(self.ctx, opts.store_json.ptr, opts.store_json.len);
        defer qjs.JS_FreeValue(self.ctx, argv[3]);
        if (qjs.isException(argv[1]) or qjs.isException(argv[2]) or qjs.isException(argv[3])) {
            qjs.releaseException(self.ctx);
            return error.OutOfMemory;
        }

        const api = qjs.JS_Call(self.ctx, prelude, qjs.JS_UNDEFINED, 4, &argv);
        if (qjs.isException(api)) {
            qjs.releaseException(self.ctx);
            return error.PreludeFailed;
        }
        defer qjs.JS_FreeValue(self.ctx, api);
        if (!qjs.isObject(api)) return error.PreludeFailed;

        const run = qjs.JS_GetPropertyStr(self.ctx, api, "run");
        defer qjs.JS_FreeValue(self.ctx, run);
        if (qjs.isException(run)) {
            qjs.releaseException(self.ctx);
            return error.PreludeFailed;
        }
        const api_settle = qjs.JS_GetPropertyStr(self.ctx, api, "settle");
        defer qjs.JS_FreeValue(self.ctx, api_settle);
        if (qjs.isException(api_settle)) {
            qjs.releaseException(self.ctx);
            return error.PreludeFailed;
        }
        const stalled = qjs.JS_GetPropertyStr(self.ctx, api, "stalled");
        defer qjs.JS_FreeValue(self.ctx, stalled);
        if (qjs.isException(stalled)) {
            qjs.releaseException(self.ctx);
            return error.PreludeFailed;
        }
        // The prelude is our own source, so a missing member is a build bug: the
        // engine would otherwise call `undefined` on the first script.
        if (!qjs.isObject(run) or !qjs.isObject(api_settle) or !qjs.isObject(stalled)) {
            return error.PreludeFailed;
        }

        self.api = .{
            .run = qjs.JS_DupValue(self.ctx, run),
            .settle = qjs.JS_DupValue(self.ctx, api_settle),
            .stalled = qjs.JS_DupValue(self.ctx, stalled),
        };
    }

    /// The source `JS_Eval` runs: a test's stub verbatim, or the embedded `prelude.js` with the four
    /// `__CM_MAX_*__` tokens replaced by `self.caps`. Pi builds its prelude the same way — its caps
    /// are template-literal interpolations (`prelude-source.js:34-43`) — so the source is identical
    /// to Pi's evaluated prelude for Pi's defaults, and a test can lower a cap without a second copy.
    fn preludeSource(self: *Engine, opts: Options) ![:0]u8 {
        if (opts.prelude_source) |stub| {
            const copy = try self.alloc.allocSentinel(u8, stub.len, 0);
            @memcpy(copy, stub);
            return copy;
        }
        const template = @embedFile("prelude.js");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.alloc);
        var i: usize = 0;
        scan: while (i < template.len) {
            for (cap_tokens, self.caps.values()) |token, value| {
                if (!std.mem.startsWith(u8, template[i..], token)) continue;
                var digits: [24]u8 = undefined;
                try out.appendSlice(self.alloc, try std.fmt.bufPrint(&digits, "{d}", .{value}));
                i += token.len;
                continue :scan;
            }
            try out.append(self.alloc, template[i]);
            i += 1;
        }
        const source = try self.alloc.allocSentinel(u8, out.items.len, 0);
        @memcpy(source, out.items);
        out.deinit(self.alloc);
        return source;
    }

    /// Calls the prelude's `stalled()`. True when it decided the run is over (it
    /// reports the failure through the bridge); false when a call is outstanding.
    fn callStalled(self: *Engine) bool {
        const result = qjs.JS_Call(self.ctx, self.api.stalled, qjs.JS_UNDEFINED, 0, null);
        if (qjs.isException(result)) {
            self.crashFromException(self.ctx);
            return true;
        }
        defer qjs.JS_FreeValue(self.ctx, result);
        return qjs.JS_ToBool(self.ctx, result) > 0;
    }

    fn freeApi(self: *Engine) void {
        qjs.JS_FreeValue(self.ctx, self.api.run);
        qjs.JS_FreeValue(self.ctx, self.api.settle);
        qjs.JS_FreeValue(self.ctx, self.api.stalled);
        self.api = .{ .run = qjs.JS_UNDEFINED, .settle = qjs.JS_UNDEFINED, .stalled = qjs.JS_UNDEFINED };
    }

    // -----------------------------------------------------------------------
    // The bridge
    // -----------------------------------------------------------------------

    /// The C function the prelude calls as `bridge(kind, a, b, c)` with strings
    /// only (`vm.js:214-256`). It records and returns; it never re-enters the VM
    /// (hard rule 6) and never throws except when the payload is broken.
    fn bridgeThunk(
        ctx: ?*qjs.JSContext,
        _: qjs.JSValueConst,
        argc: c_int,
        argv: [*]const qjs.JSValueConst,
    ) callconv(.c) qjs.JSValue {
        const c = ctx orelse return qjs.JS_UNDEFINED;
        const ctx_state = qjs.JS_GetContextOpaque(c) orelse return qjs.JS_UNDEFINED;
        const self: *Engine = @ptrCast(@alignCast(ctx_state));
        self.onBridge(c, argc, argv);
        return qjs.JS_UNDEFINED;
    }

    fn onBridge(self: *Engine, c: *qjs.JSContext, argc: c_int, argv: [*]const qjs.JSValueConst) void {
        if (argc < 1) {
            self.bridgeBroken();
            return;
        }
        var kind_buf: [16]u8 = undefined;
        const kind = copyText(c, argv[0], &kind_buf);
        if (std.mem.eql(u8, kind, "done")) {
            // `bridge("done", ok, valueOrErrorJson, writesJson)` (`prelude:95-98`,
            // `vm.js:237-253`). `ok` is a JS boolean; the payload is the returned value's JSON (or
            // undefined), and the fourth argument is `serializeWrites()` on success only.
            if (argc < 2) {
                self.bridgeBroken();
                return;
            }
            var ok_buf: [8]u8 = undefined;
            const ok_text = copyText(c, argv[1], &ok_buf);
            const ok = std.mem.eql(u8, ok_text, "true");
            const payload = if (argc >= 3) self.ownedText(c, argv[2]) else null;
            const writes = if (argc >= 4) self.ownedText(c, argv[3]) else null;
            self.onDone(ok, payload, writes);
            return;
        }
        if (std.mem.eql(u8, kind, "call") or std.mem.eql(u8, kind, "global")) {
            // `bridge(kind, id, name, argsJson)` (`prelude:194-208`, `:252-268`): the prelude has
            // registered the promise and minted the id; the host queues the request and answers it
            // with `settle` (hard rule 6: the callback records and returns, it never runs a tool).
            // A tool call and a global call travel the same queue; `target` is what the host reads.
            if (argc < 3) {
                self.bridgeBroken();
                return;
            }
            var id: f64 = 0;
            if (qjs.JS_ToFloat64(c, &id, argv[1]) < 0) {
                qjs.releaseException(c);
                self.bridgeBroken();
                return;
            }
            const name = self.stringOf(c, argv[2]) orelse {
                self.bridgeBroken();
                return;
            };
            const args_json = if (argc >= 4) self.ownedText(c, argv[3]) else null;
            self.pushCall(.{
                .id = id,
                .target = if (std.mem.eql(u8, kind, "global")) .global else .tool,
                .name = name,
                .args_json = args_json,
            });
            return;
        }
        if (std.mem.eql(u8, kind, "output")) {
            // `bridge("output", kind, data, mimeType)` (`prelude:293-305`, `vm.js:227-235`): `text`
            // and `console` carry text, `image` carries base64 data and the type the prelude
            // detected. Pi maps any other kind to a text item; so does this.
            if (argc < 3) {
                self.bridgeBroken();
                return;
            }
            var what_buf: [16]u8 = undefined;
            const what = copyText(c, argv[1], &what_buf);
            if (std.mem.eql(u8, what, "image")) {
                if (argc < 4) {
                    self.bridgeBroken();
                    return;
                }
                const data = self.stringOf(c, argv[2]) orelse {
                    self.bridgeBroken();
                    return;
                };
                const mime = self.stringOf(c, argv[3]) orelse {
                    self.alloc.free(data);
                    self.bridgeBroken();
                    return;
                };
                self.pushItem(.{ .image = .{ .data = data, .mime_type = mime } });
                return;
            }
            const text = self.stringOf(c, argv[2]) orelse {
                self.bridgeBroken();
                return;
            };
            if (std.mem.eql(u8, what, "console")) {
                self.pushItem(.{ .console = text });
            } else {
                self.pushItem(.{ .text = text });
            }
            return;
        }
        // A kind that is not part of Pi's protocol: the prelude and the host no longer agree on
        // what is being reported, so the run must fail rather than lose a message (hard rule 5).
        self.bridgeBroken();
    }

    /// Queues one nested call the prelude issued. Takes ownership of the call's
    /// strings; a queue that cannot grow is a broken bridge, not a lost call.
    fn pushCall(self: *Engine, call: types.HostCall) void {
        self.calls.append(self.alloc, call) catch {
            self.freeCall(call);
            self.bridgeBroken();
        };
    }

    /// Records one output item, taking ownership of its strings. A queue that cannot grow is a
    /// broken bridge for the same reason a call is: the host would otherwise lose output the
    /// script believes it produced.
    fn pushItem(self: *Engine, item: types.Item) void {
        self.output.append(self.alloc, item) catch {
            self.freeItem(item);
            self.bridgeBroken();
        };
    }

    fn freeItem(self: *Engine, item: types.Item) void {
        switch (item) {
            .text => |text| self.alloc.free(@constCast(text)),
            .console => |text| self.alloc.free(@constCast(text)),
            .image => |image| {
                self.alloc.free(@constCast(image.data));
                self.alloc.free(@constCast(image.mime_type));
            },
        }
    }

    /// Removes and frees the queued call `id`. The prelude deletes its own pending
    /// entry the moment `settle` runs, so the host's queue has to agree.
    fn takeCall(self: *Engine, id: f64) void {
        for (self.calls.items, 0..) |call, i| {
            if (call.id != id) continue;
            self.freeCall(call);
            _ = self.calls.orderedRemove(i);
            return;
        }
    }

    fn freeCall(self: *Engine, call: types.HostCall) void {
        self.alloc.free(call.name);
        if (call.args_json) |args| self.alloc.free(args);
    }

    /// `done(ok, payload, writes)` — the run's report (`vm.js:237-253`). Takes ownership
    /// of `payload` and `writes`.
    fn onDone(self: *Engine, ok: bool, payload: ?[]u8, writes: ?[]u8) void {
        defer {
            if (payload) |text| self.alloc.free(text);
            if (writes) |text| self.alloc.free(text);
        }
        if (self.done != null or self.failure != null) return;
        const given = payload orelse "";
        const repaired = types.repairedJson(self.alloc, given) catch {
            self.bridgeBroken();
            return;
        };
        defer if (repaired) |text| self.alloc.free(text);
        const text = repaired orelse given;

        if (ok) {
            // Pi's `parseStoreWrites` runs in the host (`execution.js:290-292`); the engine's job is
            // the JSON check every bridge payload gets, and `types.RunResult.store_writes` is the
            // decoded value CM-4's store produces from this text.
            var writes_json: ?[]u8 = null;
            if (writes) |raw| {
                if (raw.len != 0) {
                    if (!validJson(self.alloc, raw)) {
                        self.bridgeBroken();
                        return;
                    }
                    writes_json = self.alloc.dupe(u8, raw) catch {
                        self.bridgeBroken();
                        return;
                    };
                }
            }
            if (text.len == 0) {
                self.done = .{ .ok = true, .value_json = null, .writes_json = writes_json };
                return;
            }
            if (!validJson(self.alloc, text)) {
                if (writes_json) |owned| self.alloc.free(owned);
                self.bridgeBroken();
                return;
            }
            const owned = self.alloc.dupe(u8, text) catch {
                if (writes_json) |previous| self.alloc.free(previous);
                self.bridgeBroken();
                return;
            };
            self.done = .{ .ok = true, .value_json = owned, .writes_json = writes_json };
            return;
        }

        // A failure payload is `{name, message, stack}`; an empty one is a
        // prelude that threw before it could describe anything.
        var name: ?[]u8 = null;
        var message = self.alloc.dupe(u8, "") catch null;
        var stack: ?[]u8 = null;
        if (text.len != 0) {
            if (std.json.parseFromSlice(std.json.Value, self.alloc, text, .{})) |parsed| {
                defer parsed.deinit();
                switch (parsed.value) {
                    .object => |object| {
                        if (stringField(object.get("name"))) |value| name = self.alloc.dupe(u8, value) catch null;
                        if (stringField(object.get("message"))) |value| {
                            if (message) |old| self.alloc.free(old);
                            message = self.alloc.dupe(u8, value) catch null;
                        }
                        if (stringField(object.get("stack"))) |value| {
                            if (value.len != 0) stack = self.alloc.dupe(u8, value) catch null;
                        }
                    },
                    .string => |value| {
                        if (message) |old| self.alloc.free(old);
                        message = self.alloc.dupe(u8, value) catch null;
                    },
                    else => {},
                }
            } else |_| {
                self.bridgeBroken();
                return;
            }
        }
        self.done = .{ .ok = false, .value_json = null };
        self.setFailure(.{ .kind = .script, .message = message orelse emptySlice(), .stack = stack, .name = name });
    }

    /// A bridge payload the host cannot serve or parse. Hard rule 5: this is a
    /// `sandbox` failure, never a panic and never a silent drop.
    fn bridgeBroken(self: *Engine) void {
        if (self.failure != null) return;
        self.broken = true;
        self.setFailure(.{
            .kind = .sandbox,
            .message = self.alloc.dupe(u8, "Sandbox bridge broken: the VM sent a message this host cannot serve") catch emptySlice(),
        });
    }

    // -----------------------------------------------------------------------
    // Exceptions and failures
    // -----------------------------------------------------------------------

    /// A pending exception escaped the script (or the prelude). Captures its
    /// `name`, `message` and `stack` into a pz failure and clears the context.
    fn crashFromException(self: *Engine, ctx: ?*qjs.JSContext) void {
        const c = ctx orelse self.ctx;
        if (self.stop != null) {
            // quickjs raises `InternalError: interrupted` for a stop; the caller's
            // deadline/cancel is the real reason and the more useful message.
            qjs.releaseException(c);
            self.crashFromStop();
            return;
        }
        const exc = qjs.JS_GetException(c);
        defer qjs.JS_FreeValue(c, exc);

        const name = self.readProperty(c, exc, "name");
        const frames = self.readProperty(c, exc, "stack");
        var message = self.readProperty(c, exc, "message");
        if (message == null and !qjs.JS_IsError(exc)) message = self.stringOf(c, exc);
        const final_message = message orelse self.alloc.dupe(u8, "") catch emptySlice();
        const final_name = name orelse self.alloc.dupe(u8, "Error") catch emptySlice();
        const stack = composeErrorText(self.alloc, final_name, final_message, frames) catch null;
        if (frames) |text| self.alloc.free(text);

        self.setFailure(.{
            .kind = .script,
            .message = final_message,
            .stack = stack,
            .name = final_name,
        });
        self.state = .crashed;
    }

    /// Turns the sticky stop into the failure Pi reports: a timeout for a
    /// deadline or a spent budget (`inline.js:24-31`), an abort for the caller's
    /// flag (`execution.js:142-154`).
    fn crashFromStop(self: *Engine) void {
        const stop = self.stop orelse return;
        if (self.failure == null) {
            const kind: types.FailureKind = switch (stop) {
                .timeout, .budget => .timeout,
                .aborted => .aborted,
            };
            const message = switch (stop) {
                .budget => std.fmt.allocPrint(
                    self.alloc,
                    "Execution exceeded its interrupt budget of {d}",
                    .{self.limits.interrupt_budget},
                ) catch emptySlice(),
                .timeout => std.fmt.allocPrint(
                    self.alloc,
                    "Execution timed out after {d} ms",
                    .{self.timeout_ms orelse 0},
                ) catch emptySlice(),
                .aborted => self.alloc.dupe(u8, "Execution aborted") catch emptySlice(),
            };
            self.setFailure(.{ .kind = kind, .message = message });
        }
        self.state = .crashed;
    }

    fn setFailure(self: *Engine, failure: types.Failure) void {
        if (self.failure) |old| self.freeFailure(old);
        self.failure = failure;
    }

    fn freeFailure(self: *Engine, failure: types.Failure) void {
        self.alloc.free(failure.message);
        if (failure.stack) |text| self.alloc.free(text);
        if (failure.name) |text| self.alloc.free(text);
    }

    /// Reads one own property as owned text; null when it is absent, not
    /// printable, or its getter threw (the getter's exception is dropped).
    fn readProperty(self: *Engine, c: *qjs.JSContext, obj: qjs.JSValueConst, prop: [:0]const u8) ?[]u8 {
        const value = qjs.JS_GetPropertyStr(c, obj, prop.ptr);
        if (qjs.isException(value)) {
            qjs.releaseException(c);
            return null;
        }
        defer qjs.JS_FreeValue(c, value);
        if (qjs.isUndefined(value)) return null;
        return self.stringOf(c, value);
    }

    /// `String(value)` as owned UTF-8 (with its length: a bridge payload may
    /// contain NUL bytes).
    fn stringOf(self: *Engine, c: *qjs.JSContext, value: qjs.JSValueConst) ?[]u8 {
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(c, &len, value, false) orelse {
            qjs.releaseException(c);
            return null;
        };
        defer qjs.JS_FreeCString(c, text);
        return self.alloc.dupe(u8, text[0..len]) catch null;
    }

    /// One bridge argument as owned text; null when it is absent or unprintable.
    fn ownedText(self: *Engine, c: *qjs.JSContext, value: qjs.JSValueConst) ?[]u8 {
        if (qjs.isUndefined(value)) return null;
        return self.stringOf(c, value);
    }

    fn newStringOrUndefined(self: *Engine, text: ?[]const u8) !qjs.JSValue {
        const value = text orelse return qjs.JS_UNDEFINED;
        const js = qjs.JS_NewStringLen(self.ctx, value.ptr, value.len);
        if (qjs.isException(js)) {
            qjs.releaseException(self.ctx);
            return error.OutOfMemory;
        }
        return js;
    }
};

/// Zero-length owned slice for the out-of-memory fallbacks: `allocator.free` is a
/// no-op for it, so a failure with no text never frees a foreign pointer.
fn emptySlice() []u8 {
    return @constCast("");
}

/// Copies a bridge argument into `buf` (truncating), so a kind or a flag can be
/// compared without allocating inside the callback.
fn copyText(c: *qjs.JSContext, value: qjs.JSValueConst, buf: []u8) []const u8 {
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(c, &len, value, false) orelse {
        qjs.releaseException(c);
        return buf[0..0];
    };
    defer qjs.JS_FreeCString(c, text);
    const n = @min(len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

/// Pi's `errorText` (`prelude:159-179`), host side: `Name: message` and then the
/// frames quickjs reported. A quickjs stack lists frames only, so the prefix is
/// what makes a captured exception read like V8's — and what the model-facing
/// error text of CM-4 keeps showing.
fn composeErrorText(
    alloc: std.mem.Allocator,
    name: []const u8,
    message: []const u8,
    frames: ?[]const u8,
) ![]u8 {
    const head = if (message.len == 0)
        try alloc.dupe(u8, name)
    else
        try std.fmt.allocPrint(alloc, "{s}: {s}", .{ name, message });
    const text = frames orelse return head;
    if (text.len == 0) return head;
    if (std.mem.startsWith(u8, text, head)) {
        alloc.free(head);
        return try alloc.dupe(u8, text);
    }
    defer alloc.free(head);
    return std.fmt.allocPrint(alloc, "{s}\n{s}", .{ head, text });
}

/// Is `text` JSON? The engine never interprets the returned value, but a payload
/// that is not JSON means the prelude (or something that reached into it) is
/// broken, and hard rule 5 says not to trust it. Validation scans without
/// building a tree, because a returned value may be large.
fn validJson(alloc: std.mem.Allocator, text: []const u8) bool {
    return std.json.validate(alloc, text) catch false;
}

fn stringField(value: ?std.json.Value) ?[]const u8 {
    const inner = value orelse return null;
    return switch (inner) {
        .string => |text| text,
        else => null,
    };
}
