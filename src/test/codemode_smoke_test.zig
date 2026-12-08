//! CM-1: the vendored quickjs-ng engine is in the build and evaluates JavaScript.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §3.1-§3.4 and package CM-1.
//! Selected with `zig build test -Dtest-filter=CM1`.
//!
//! The C library comes from `quickJsLib` in `build.zig`; the binding under test
//! is `src/core/codemode/qjs.zig`. The ABI test compiles the real
//! `vendor/quickjs-ng/quickjs.h` with `addTranslateC` (suite only — product code
//! never sees a translated header, plan finding F2) and compares it with the
//! hand-written declarations.

const std = @import("std");
const qjs = @import("../core/codemode/qjs.zig");

/// One runtime plus one context, the pair every QuickJS host creates per script
/// (plan §3.5, "one VM per call").
const Engine = struct {
    rt: *qjs.JSRuntime,
    ctx: *qjs.JSContext,

    fn init() !Engine {
        const rt = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer qjs.JS_FreeRuntime(rt);
        const ctx = qjs.JS_NewContext(rt) orelse return error.OutOfMemory;
        return .{ .rt = rt, .ctx = ctx };
    }

    fn deinit(self: Engine) void {
        qjs.JS_FreeContext(self.ctx);
        qjs.JS_FreeRuntime(self.rt);
    }
};

test "CM1 engine evaluates 1+1" {
    var engine = try Engine.init();
    defer engine.deinit();

    try std.testing.expectEqual(@as(f64, 2.0), try qjs.evalNumber(engine.ctx, "1+1"));
    // The engine is a real JavaScript engine, not an arithmetic shortcut.
    try std.testing.expectEqual(@as(f64, 4.0), try qjs.evalNumber(engine.ctx, "Math.max(2, 4)"));
    try std.testing.expectEqual(
        @as(f64, 3.0),
        try qjs.evalNumber(engine.ctx, "JSON.parse('{\"a\":3}').a"),
    );
}

test "CM1 a syntax error is an exception" {
    var engine = try Engine.init();
    defer engine.deinit();

    // `JS_Eval` reports a parse failure the same way it reports a throw: the
    // returned value has JS_TAG_EXCEPTION and the error waits in the context.
    const raw = qjs.eval(engine.ctx, "1 +", "codemode-syntax-error.js");
    try std.testing.expect(qjs.isException(raw));
    try std.testing.expectEqual(@as(i32, qjs.JS_TAG_EXCEPTION), qjs.valueTag(raw));

    var buf: [512]u8 = undefined;
    const text = qjs.takeExceptionText(engine.ctx, &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "SyntaxError") != null);

    // After the exception was taken the context is clean: the next eval works.
    try std.testing.expectEqual(@as(f64, 2.0), try qjs.evalNumber(engine.ctx, "1+1"));

    // The helper path reports the same thing as an error, and leaves no
    // exception behind for the next call.
    try std.testing.expectError(error.JSException, qjs.evalNumber(engine.ctx, "= 1"));
    try std.testing.expectEqual(@as(f64, 2.0), try qjs.evalNumber(engine.ctx, "1+1"));
}

test "CM1 runtime frees without leaks" {
    // pz hands quickjs-ng no custom allocator: `JS_NewRuntime` allocates through
    // the C library's malloc/free (plan §3.3 defers `JS_NewRuntime2`), so the
    // observable proof is the engine's own accounting. The snapshot is taken at
    // the same point of identical iterations, after one warm-up cycle: any leak
    // — a runtime that is never freed, a JSValue or an exception string that is
    // not freed — accumulates and shows up as a larger malloc_count or
    // memory_used_size in the last iteration than in the second one.
    const iterations = 200;
    var baseline: qjs.JSMemoryUsage = undefined;
    var last: qjs.JSMemoryUsage = undefined;

    for (0..iterations) |i| {
        const rt = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
        const ctx = qjs.JS_NewContext(rt) orelse return error.OutOfMemory;
        const value = try qjs.evalNumber(ctx, "1+1");
        try std.testing.expectEqual(@as(f64, 2.0), value);
        // Exercise the exception path too: it is where a forgetful binding
        // (a JSValue that is never freed, an exception left pending) leaks.
        try std.testing.expectError(error.JSException, qjs.evalNumber(ctx, "1 +"));
        qjs.JS_ComputeMemoryUsage(rt, &last);
        if (i == 1) baseline = last;
        qjs.JS_FreeContext(ctx);
        qjs.JS_FreeRuntime(rt);
    }

    try std.testing.expectEqual(baseline.malloc_count, last.malloc_count);
    try std.testing.expectEqual(baseline.memory_used_size, last.memory_used_size);
    try std.testing.expectEqual(baseline.memory_used_count, last.memory_used_count);
    // A runtime plus a context plus one evaluated script is a handful of live
    // allocations; a per-iteration leak would already be hundreds by now.
    try std.testing.expect(last.malloc_count > 0);
}

test "CM1 qjs: the JSValue ABI matches quickjs.h" {
    const c = @import("qjs_c");

    // quickjs.h, 64-bit: `typedef struct JSValue { JSValueUnion u; int64_t tag; }`
    // — 16 bytes, tag at offset 8.
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(qjs.JSValue));
    try std.testing.expectEqual(@as(usize, @sizeOf(c.JSValue)), @sizeOf(qjs.JSValue));
    try std.testing.expectEqual(@as(usize, @alignOf(c.JSValue)), @alignOf(qjs.JSValue));
    try std.testing.expectEqual(@as(usize, @sizeOf(c.JSValueUnion)), @sizeOf(qjs.JSValueUnion));
    if (!qjs.nan_boxing) {
        try std.testing.expectEqual(@as(usize, @offsetOf(c.JSValue, "u")), @offsetOf(qjs.JSValue, "u"));
        try std.testing.expectEqual(@as(usize, @offsetOf(c.JSValue, "tag")), @offsetOf(qjs.JSValue, "tag"));
        try std.testing.expectEqual(@as(usize, 0), @offsetOf(qjs.JSValue, "u"));
        try std.testing.expectEqual(@as(usize, 8), @offsetOf(qjs.JSValue, "tag"));
    }

    // Every tag this binding names is the header's tag.
    try std.testing.expectEqual(@as(i32, c.JS_TAG_BIG_INT), qjs.JS_TAG_BIG_INT);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_SYMBOL), qjs.JS_TAG_SYMBOL);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_STRING), qjs.JS_TAG_STRING);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_STRING_ROPE), qjs.JS_TAG_STRING_ROPE);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_MODULE), qjs.JS_TAG_MODULE);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_OBJECT), qjs.JS_TAG_OBJECT);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_INT), qjs.JS_TAG_INT);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_BOOL), qjs.JS_TAG_BOOL);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_NULL), qjs.JS_TAG_NULL);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_UNDEFINED), qjs.JS_TAG_UNDEFINED);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_EXCEPTION), qjs.JS_TAG_EXCEPTION);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_SHORT_BIG_INT), qjs.JS_TAG_SHORT_BIG_INT);
    try std.testing.expectEqual(@as(i32, c.JS_TAG_FLOAT64), qjs.JS_TAG_FLOAT64);
    try std.testing.expectEqual(@as(c_int, c.JS_EVAL_TYPE_GLOBAL), qjs.JS_EVAL_TYPE_GLOBAL);

    // The accounting struct the leak test reads has the header's shape.
    try std.testing.expectEqual(@as(usize, @sizeOf(c.JSMemoryUsage)), @sizeOf(qjs.JSMemoryUsage));
    try std.testing.expectEqual(
        @as(usize, @offsetOf(c.JSMemoryUsage, "malloc_count")),
        @offsetOf(qjs.JSMemoryUsage, "malloc_count"),
    );
    try std.testing.expectEqual(
        @as(usize, @offsetOf(c.JSMemoryUsage, "memory_used_size")),
        @offsetOf(qjs.JSMemoryUsage, "memory_used_size"),
    );
    try std.testing.expectEqual(
        @as(usize, @offsetOf(c.JSMemoryUsage, "binary_object_size")),
        @offsetOf(qjs.JSMemoryUsage, "binary_object_size"),
    );
}
