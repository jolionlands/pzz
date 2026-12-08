//! CM-5: the host half of the codemode bridge — the tool table the prelude binds, and the loop that
//! answers the VM's nested calls through pz's own tool pipeline.
//!
//! Pi source: `.pi-ref/1.4.0/pi-codemode/dist/runtime/execution.js` (`handleCall` :304-336, the tool
//! table :157-168) and `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js`
//! (`toScriptValue` :417-425). Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.4, §1.6, §3.5 and
//! package CM-5.
//!
//! What the host owns, and the VM does not:
//!
//! * **the tool table** (`toolsJson`), which `prelude.js` turns into `tools.<name>` and `ALL_TOOLS`
//!   (`prelude:194-250`). One row per callable tool: the registry's name, the identifier a script
//!   calls it by, and the sample `ALL_TOOLS` shows (`execute.js:451-454`).
//! * **serving a call** (`serve`): Pi's `Execution.handleCall` made synchronous by decision D-5a.
//!   Every `bridge("call", id, name, argsJson)` the engine queued runs through `tools.Nested`, which
//!   is the loop's `runTool` — the same argument validation, path resolution, Plan guard, policy
//!   registry, approval hook and dispatch a direct model call gets, not the raw registry.
//! * **the value a script receives** (`toScriptValue`): a tool that declares an `outputSchema` and
//!   returned `structuredContent` resolves to that object, *also* when the result reports a failure
//!   in its fields (Pi's MCP-shaped error, and what P-50's acceptance calls "a tool returning an
//!   object resolves when it reports failure in its fields"); any other tool resolves to its text;
//!   a failure without structured content rejects with the tool's text, or `Tool "<name>" failed`
//!   when the text is empty.
//! * **cancellation and the deadline** (`ScriptCancel`): a nested call carries a cancel source that
//!   fires when the script's own cancel flag does — or when its deadline passes, which a tool that
//!   is already running cannot otherwise observe. Pi gives every pending call an `AbortController`
//!   and aborts it in `finish()` (`execution.js:337-349`); pz polls the same conditions.
//!
//! * **a global call** (`answerGlobal`): `bridge("global", id, name, argsJson)` is the same queue
//!   as a tool call, and CM-6's `globals.zig` answers it through `Discovery.execute` — Pi's
//!   `createDiscoveryGlobals` (`execute.js:592-658`). A run without a `Discovery` rejects the call
//!   as `Unknown global "<name>"`, which is Pi's own answer for a name no executor serves.
//!
//! What this file deliberately does **not** own: the call records and the model-facing result text
//! (CM-7's `codemode_run.zig`), the discovery globals themselves (CM-6's `globals.zig`), the
//! prelude's own `text`/`image`/`console`/`store` (they never reach the host), and the engine's
//! limits and interrupts (CM-2). `serve` is the scheduler CM-7 wraps; it stops at the engine's
//! terminal verdict and leaves the output items to the caller.
//!
//! `src/core/codemode/mod.zig` does not re-export this file: the facade is also a module root for
//! the standalone `qjs-smoke` binary (`build.zig:315-339`), and the bridge needs `src/core/tools.zig`,
//! which that module deliberately does not carry.

const std = @import("std");
const tools = @import("../tools.zig");
const catalogue_mod = @import("../tools/codemode_catalogue.zig");
const engine_mod = @import("engine.zig");
const globals_mod = @import("globals.zig");
const types = @import("types.zig");

const Engine = engine_mod.Engine;
const Catalogue = catalogue_mod.Catalogue;

/// What the host knows when it serves a run's nested requests: the catalogue of callable tools
/// (CM-5) and, when the run offers them, the discovery globals (CM-6). One value keeps `serve`'s
/// signature stable as packages land — CM-7 passes the same host the executor builds.
pub const Host = struct {
    catalogue: *const Catalogue,
    /// Pi's `createDiscoveryGlobals` (`execute.js:592-658`). Null means the run offers no globals;
    /// a `global` call is then rejected as `Unknown global "<name>"`, which is what Pi's
    /// `handleCall` does for a name no executor answers (`execution.js:311-313`).
    discovery: ?*globals_mod.Discovery = null,
};

/// One row of the prelude's tool table (`execution.js:157-168`):
/// `{ name, jsName, description }`, where `name` is the registry's name (also the key a script may
/// use verbatim), `jsName` is `toCodemodeIdentifier(name)`, and `description` is the sample
/// `ALL_TOOLS` carries.
pub const ToolRow = struct {
    name: []const u8,
    jsName: []const u8,
    description: []const u8,
};

/// `JSON.stringify(tools)` for the prelude (`vm.js:258`), from the catalogue of the run. The caller
/// owns the text.
pub fn toolsJson(alloc: std.mem.Allocator, catalogue: *const Catalogue) ![]u8 {
    const rows = try alloc.alloc(ToolRow, catalogue.entries.len);
    defer alloc.free(rows);
    for (catalogue.entries, rows) |entry, *row| row.* = .{
        .name = entry.name,
        .jsName = entry.js_name,
        .description = entry.description,
    };
    return std.json.Stringify.valueAlloc(alloc, rows, .{});
}

/// Drives a started engine to its terminal verdict, answering every nested call through `nested`
/// with the metadata in `catalogue`. `cancel` is the script's own cancellation — in the executor the
/// codemode tool call's `tools.CancelSrc`, in a test whatever the test holds — and is combined with
/// each nested call's.
///
/// This is the whole scheduler: `engine.drain()` decides, the head of the engine's call queue is
/// served synchronously (D-5a), and the promise the prelude is holding is settled with what the tool
/// answered. Nothing else runs JS. `.awaiting_call` is never returned: a call is served the moment
/// the queue stops moving.
pub fn serve(
    engine: *Engine,
    nested: *tools.Nested,
    host: Host,
    cancel: ?*tools.CancelSrc,
) !engine_mod.Drain {
    var script_cancel = ScriptCancel{ .engine = engine, .script = cancel };
    while (true) {
        switch (engine.drain()) {
            .done => return .done,
            .crashed => return .crashed,
            .awaiting_call => {
                // A cancel or a deadline that arrived while the last tool ran ends the run before
                // another call is served: Pi's `finish()` keeps the first terminal event
                // (`execution.js:142-154`) and aborts every pending call.
                if (stopVerdict(engine)) return .crashed;
                const call = engine.pending() orelse return error.NoPendingCall;
                answer(engine, nested, host, &script_cancel.cancel_src, call) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    // The VM stopped under the settle (an interrupt, a deadline, an escape): the
                    // engine already holds the failure, and Pi discards a reply to a finished run.
                    if (engine.interrupt() != null or engine.stopSet()) return .crashed;
                    return err;
                };
                if (stopVerdict(engine)) return .crashed;
            },
        }
    }
}

/// Whether the run stopped while a tool was running. `drain` turns the engine's sticky stop into
/// the run's failure (`.aborted`, `.timeout`, …), so it is drained before the verdict is read.
fn stopVerdict(engine: *Engine) bool {
    engine.checkStop();
    if (!engine.stopSet()) return false;
    _ = engine.drain();
    return true;
}

/// Serves one queued call: run it through the pipeline (a tool) or the discovery globals (a global),
/// then settle the prelude's promise with Pi's `toScriptValue` (`execute.js:417-425`) or the global's
/// value (`execute.js:304-336`).
fn answer(
    engine: *Engine,
    nested: *tools.Nested,
    host: Host,
    cancel: *tools.CancelSrc,
    call: types.HostCall,
) !void {
    if (call.target == .global) return answerGlobal(engine, host, call);
    const catalogue = host.catalogue;
    const a = engine.alloc;
    const entry = catalogue.find(call.name) orelse {
        // The prelude's guard rejects an unknown member before a call is issued, so this is a table
        // the host and the prelude disagree about. Pi's answer to an unknown tool is an
        // `Unknown tool "<name>"` rejection (`execution.js:311-313`), never a silent drop.
        const message = try std.fmt.allocPrint(a, "Unknown tool \"{s}\"", .{call.name});
        defer a.free(message);
        try engine.settle(call.id, false, message, null);
        return;
    };

    var outcome = try nested.run(.{
        .name = entry.name,
        .args_json = call.args_json orelse "{}",
        .cancel = cancel,
    });
    defer outcome.deinit();

    // Pi: `if (tool.outputSchema && result.structuredContent !== undefined) return structuredContent`
    // — an error result that carries one resolves, so a script checks the object's fields instead of
    // catching. This is P-50's "a tool returning an object resolves when it reports failure in its
    // fields".
    if (entry.output_schema != null) {
        if (outcome.structured_json) |structured| {
            try engine.settle(call.id, true, structured, null);
            return;
        }
    }
    if (outcome.is_error) {
        // `throw new Error(text || \`Tool "${tool.name}" failed\`)`.
        if (outcome.text.len != 0) {
            try engine.settle(call.id, false, outcome.text, null);
            return;
        }
        const message = try std.fmt.allocPrint(a, "Tool \"{s}\" failed", .{entry.name});
        defer a.free(message);
        try engine.settle(call.id, false, message, null);
        return;
    }
    // Any other tool resolves to its joined text (`textOf(result)`), as a JSON string so the
    // prelude's `JSON.parse` hands the script a JS string.
    const payload = try std.json.Stringify.valueAlloc(a, outcome.text, .{});
    defer a.free(payload);
    try engine.settle(call.id, true, payload, null);
}

/// Serves a `global` call (`execution.js:304-336` with the globals map of `createDiscoveryGlobals`).
/// The discovery helpers answer synchronously, so there is no cancel source to plumb: Pi runs them
/// directly too, and none of them performs I/O. A `undefined` result settles as an undefined value
/// (`payload` null), and a thrown message rejects the script's promise with exactly that text.
fn answerGlobal(engine: *Engine, host: Host, call: types.HostCall) !void {
    const a = engine.alloc;
    const discovery = host.discovery orelse {
        const message = try std.fmt.allocPrint(a, "Unknown global \"{s}\"", .{call.name});
        defer a.free(message);
        try engine.settle(call.id, false, message, null);
        return;
    };
    const reply = discovery.execute(a, call.name, call.args_json) catch |err| {
        if (err == error.OutOfMemory) return err;
        const message = try std.fmt.allocPrint(a, "Unknown global \"{s}\"", .{call.name});
        defer a.free(message);
        try engine.settle(call.id, false, message, null);
        return;
    };
    switch (reply) {
        .value => |payload| {
            defer if (payload) |text| a.free(text);
            try engine.settle(call.id, true, payload, null);
        },
        .err => |message| {
            defer a.free(message);
            try engine.settle(call.id, false, message, null);
        },
    }
}

/// The cancel source a nested call carries: the script's own cancel flag, or the engine's stop —
/// which covers a deadline that passed while the tool was running. The deadline check reads the
/// clock, and a tool may poll this in a tight loop, so it is throttled to one read per 256 polls,
/// exactly as the engine's own handler throttles it (plan §3.5: the handler allocates nothing and
/// makes no syscall per poll).
const ScriptCancel = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isCanceled).vt },
    engine: *Engine,
    script: ?*tools.CancelSrc = null,
    polls: u32 = 0,

    fn isCanceled(self: *@This()) bool {
        if (self.script) |script| if (script.isCanceled()) return true;
        if (self.engine.stopSet()) return true;
        self.polls +%= 1;
        if (self.polls % 256 != 1) return false;
        return self.engine.expired();
    }
};
