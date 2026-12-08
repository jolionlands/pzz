//! CM-1/CM-2: the shipped QuickJS smoke harness.
//!
//! `zig build qjs-smoke` builds this exe, runs it and asserts it prints `2`; the
//! same exe is installed by the two Windows cross-builds, because a cross-built
//! PE cannot run on this Linux host and the Windows sign-off checklist (plan §6)
//! runs it there. `zig build test` runs it too.
//!
//! CM-1 gives it one runtime, one context, one `JS_Eval("1+1")`. CM-2 adds the
//! engine wrapper: the two Windows cross-builds are the only thing that
//! type-checks `engine.zig` for those targets (nothing in the product path
//! reaches it before CM-7), so it is exercised here as well. Stdout is still
//! exactly `2\n`; a failure of either half is an error and a non-zero exit.

const std = @import("std");
const iog = @import("iog");
const codemode = @import("codemode");
const qjs = codemode.qjs;

pub fn main(init: std.process.Init) !void {
    iog.init(init.io);

    const rt = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(rt);
    const ctx = qjs.JS_NewContext(rt) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);

    const value = try qjs.evalNumber(ctx, "1+1");

    // Print the shortest exact text for an integral result: the point of the
    // harness is that `zig build qjs-smoke` compares stdout to "2\n".
    var buf: [64]u8 = undefined;
    const text = if (value == @trunc(value) and @abs(value) < 1e15)
        try std.fmt.bufPrint(&buf, "{d}\n", .{@as(i64, @intFromFloat(value))})
    else
        try std.fmt.bufPrint(&buf, "{d}\n", .{value});
    try iog.stdoutWrite(text);

    try engineSmoke();
}

/// CM-2: one script through the engine — Pi's limits, the wrapper, the job
/// queue — twice awaiting so the drain path is what produces the value.
fn engineSmoke() !void {
    var vm = try codemode.engine.Engine.init(std.heap.page_allocator, .{});
    defer vm.deinit();
    try vm.start(
        \\var n = 0;
        \\await null;
        \\n += 6;
        \\await Promise.resolve();
        \\n *= 7;
        \\return n;
    );
    while (true) {
        switch (vm.drain()) {
            .done, .crashed => break,
            .awaiting_call => return error.UnexpectedNestedCall,
        }
    }
    const report = vm.report();
    if (!report.ok) return error.EngineRunFailed;
    const result = report.value_json orelse return error.EngineRunFailed;
    if (!std.mem.eql(u8, result, "42")) return error.EngineRunFailed;
}
