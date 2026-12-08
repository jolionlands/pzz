//! CM-1/CM-2: hand-written externs for the vendored quickjs-ng engine (v0.18.0).
//!
//! Zig 0.17 has no `@cImport` (plan finding F2), so every declaration in this
//! file is transcribed by hand from `vendor/quickjs-ng/quickjs.h`. Plan hard
//! rule 9: this is the only place in `src/` that names the C API; the header is
//! never translated into a Zig module for product code (`addTranslateC` is used
//! by the ABI test in `src/test/codemode_smoke_test.zig` only).
//!
//! The engine itself is compiled by `zig build` (`quickJsLib` in `build.zig`,
//! plan §3.1/§3.2) from the four translation units upstream's `qjs_sources`
//! lists — dtoa.c, libregexp.c, libunicode.c, quickjs.c — into one static
//! library that the pz exe and every test binary link.
//!
//! Scope: CM-2 completes plan §3.3's subset — the limits (`JS_SetMemoryLimit`,
//! `JS_SetMaxStackSize`, `JS_UpdateStackTop`), the interrupt handler, the job
//! queue, string/object/array values, properties, `JS_Call`, the C-function
//! constructor the bridge callback is built with, and the throw helpers.
//! Everything else (module loaders, custom allocators, typed arrays, promise
//! hooks) stays out: plan §3.3 lists it as not needed, and hard rule 3 keeps the
//! sandbox's capability surface at the tool table.
//!
//! Two declarations are deliberately *not* transcribed as the header spells
//! them: `JS_NewBool` and `JS_NewCFunction` are `static inline` in
//! `quickjs.h`, so no such symbol exists in the archive. `mkval`/`JS_TRUE`/
//! `JS_FALSE` cover the first, and `JS_NewCFunction2` (the exported function
//! the inline wrapper calls) covers the second.

/// Opaque engine handles; `quickjs.h` only forward-declares them.
pub const JSRuntime = opaque {};
pub const JSContext = opaque {};

// ---------------------------------------------------------------------------
// JSValue: the ABI
// ---------------------------------------------------------------------------
//
// `quickjs.h` picks one of two representations:
//
//  * NaN boxing — the header defines `JS_NAN_BOXING 1` itself when
//    `INTPTR_MAX < INT64_MAX`, i.e. on every 32-bit target. `JSValue` is then a
//    `uint64_t`: the high 32 bits are the tag, the low 32 are the payload (or
//    an int32), and doubles are stored with the `JS_FLOAT64_TAG_ADDEND` bias.
//  * otherwise — a 16-byte struct: `union JSValueUnion { uint64_t; double;
//    void *; int32_t short_big_int; }` plus `int64_t tag`.
//
// All three targets pz ships (x86_64-linux, x86_64-windows, aarch64-windows) are
// 64-bit, so the struct is what we get. The NaN-boxed branch is here so a
// 32-bit target would build a *correct* binding rather than a silently corrupt
// one; the ABI test asserts the size and tag offset agree with the real header.

/// True when `quickjs.h` would define `JS_NAN_BOXING` (32-bit targets).
pub const nan_boxing = @sizeOf(usize) < 8;

pub const JSValueUnion = extern union {
    uint64: u64,
    float64: f64,
    ptr: ?*anyopaque,
    short_big_int: i32,
};

pub const JSValue = if (nan_boxing) u64 else extern struct {
    u: JSValueUnion,
    tag: i64,
};

/// `JSValueConst` is `JSValue` unless `JS_CHECK_JSVALUE` is defined (it never is
/// here; upstream says that build mode does not produce working code).
pub const JSValueConst = JSValue;

/// Tag values, verbatim from the `enum` in `quickjs.h`.
pub const JS_TAG_FIRST: i32 = -9;
pub const JS_TAG_BIG_INT: i32 = -9;
pub const JS_TAG_SYMBOL: i32 = -8;
pub const JS_TAG_STRING: i32 = -7;
pub const JS_TAG_STRING_ROPE: i32 = -6;
pub const JS_TAG_MODULE: i32 = -3;
pub const JS_TAG_FUNCTION_BYTECODE: i32 = -2;
pub const JS_TAG_OBJECT: i32 = -1;
pub const JS_TAG_INT: i32 = 0;
pub const JS_TAG_BOOL: i32 = 1;
pub const JS_TAG_NULL: i32 = 2;
pub const JS_TAG_UNDEFINED: i32 = 3;
pub const JS_TAG_UNINITIALIZED: i32 = 4;
pub const JS_TAG_CATCH_OFFSET: i32 = 5;
pub const JS_TAG_EXCEPTION: i32 = 6;
pub const JS_TAG_SHORT_BIG_INT: i32 = 7;
pub const JS_TAG_FLOAT64: i32 = 8;

/// `JS_EVAL_TYPE_GLOBAL` (the low two bits of the eval flags).
pub const JS_EVAL_TYPE_GLOBAL: c_int = 0;

/// `JS_VALUE_GET_TAG(v)` — the sign-extended tag.
pub fn valueTag(v: JSValue) i32 {
    if (nan_boxing) return @bitCast(@as(u32, @truncate(v >> 32)));
    return @as(i32, @truncate(v.tag));
}

/// `JS_MKVAL(tag, int32)` — a value that carries an int32 payload.
pub fn mkval(tag: i32, int32: i32) JSValue {
    if (nan_boxing) {
        const tag_bits = @as(u64, @bitCast(@as(i64, tag))) << 32;
        return tag_bits | @as(u64, @as(u32, @bitCast(int32)));
    }
    return .{ .u = .{ .uint64 = @as(u32, @bitCast(int32)) }, .tag = @as(i64, tag) };
}

pub const JS_UNDEFINED: JSValue = mkval(JS_TAG_UNDEFINED, 0);
pub const JS_NULL: JSValue = mkval(JS_TAG_NULL, 0);
pub const JS_EXCEPTION: JSValue = mkval(JS_TAG_EXCEPTION, 0);
pub const JS_TRUE: JSValue = mkval(JS_TAG_BOOL, 1);
pub const JS_FALSE: JSValue = mkval(JS_TAG_BOOL, 0);

/// `JS_IsException(v)` — the exception check.
pub fn isException(v: JSValue) bool {
    return valueTag(v) == JS_TAG_EXCEPTION;
}

/// `JS_IsUndefined(v)` (a `static inline` in the header).
pub fn isUndefined(v: JSValue) bool {
    return valueTag(v) == JS_TAG_UNDEFINED;
}

/// `JS_IsObject(v)`: the tag is one of the reference tags (`JS_TAG_OBJECT` and
/// below). `JS_GetPropertyStr` works on primitives too, but code that wants to
/// read `e.message` off a thrown value should only do so when this is true.
pub fn isObject(v: JSValue) bool {
    return valueTag(v) < 0;
}

// ---------------------------------------------------------------------------
// Runtime and context
// ---------------------------------------------------------------------------

pub extern fn JS_NewRuntime() ?*JSRuntime;
pub extern fn JS_FreeRuntime(rt: ?*JSRuntime) void;
pub extern fn JS_NewContext(rt: ?*JSRuntime) ?*JSContext;
pub extern fn JS_FreeContext(ctx: ?*JSContext) void;
pub extern fn JS_GetRuntime(ctx: ?*JSContext) ?*JSRuntime;
pub extern fn JS_SetContextOpaque(ctx: ?*JSContext, ctx_state: ?*anyopaque) void;
pub extern fn JS_GetContextOpaque(ctx: ?*JSContext) ?*anyopaque;

// ---------------------------------------------------------------------------
// Limits and the interrupt handler (plan §3.3, §3.5)
// ---------------------------------------------------------------------------
//
// Pi's numbers (`run.js:21`, `inline.js:5`): a 256 MiB heap and a 256 KiB native
// stack per script. The stack limit is what turns deep recursion into a
// catchable `RangeError` instead of a dead process (`vm.js:135-137`), and it is
// measured from the native stack pointer, so `JS_UpdateStackTop` has to run
// where the script will run.

/// `limit == 0` disables the check. Memory over the limit throws
/// `InternalError: out of memory`, which quickjs marks uncatchable.
pub extern fn JS_SetMemoryLimit(rt: ?*JSRuntime, limit: usize) void;
/// `stack_size == 0` disables the check. Overflow throws
/// `RangeError: Maximum call stack size exceeded`.
pub extern fn JS_SetMaxStackSize(rt: ?*JSRuntime, stack_size: usize) void;
/// Re-baselines the stack pointer the limit is measured from.
pub extern fn JS_UpdateStackTop(rt: ?*JSRuntime) void;

/// quickjs-ng v0.18.0: `typedef int JSInterruptHandler(JSContext *ctx, void *opaque)`.
/// A non-zero return throws an uncatchable `InternalError: interrupted`.
pub const JSInterruptHandler = *const fn (ctx: ?*JSContext, handler_state: ?*anyopaque) callconv(.c) c_int;
pub extern fn JS_SetInterruptHandler(rt: ?*JSRuntime, cb: ?JSInterruptHandler, handler_state: ?*anyopaque) void;

// ---------------------------------------------------------------------------
// Values, properties and calls
// ---------------------------------------------------------------------------

pub extern fn JS_NewNumber(ctx: ?*JSContext, d: f64) JSValue;
pub extern fn JS_NewStringLen(ctx: ?*JSContext, str: [*]const u8, len: usize) JSValue;
pub extern fn JS_NewObject(ctx: ?*JSContext) JSValue;
pub extern fn JS_NewArray(ctx: ?*JSContext) JSValue;
pub extern fn JS_GetGlobalObject(ctx: ?*JSContext) JSValue;
pub extern fn JS_DupValue(ctx: ?*JSContext, v: JSValueConst) JSValue;
pub extern fn JS_ToBool(ctx: ?*JSContext, v: JSValueConst) c_int;
pub extern fn JS_GetPropertyStr(ctx: ?*JSContext, this_obj: JSValueConst, prop: [*:0]const u8) JSValue;
pub extern fn JS_SetPropertyStr(ctx: ?*JSContext, this_obj: JSValueConst, prop: [*:0]const u8, val: JSValue) c_int;
pub extern fn JS_SetPropertyUint32(ctx: ?*JSContext, this_obj: JSValueConst, idx: u32, val: JSValue) c_int;
pub extern fn JS_DefinePropertyValueStr(
    ctx: ?*JSContext,
    this_obj: JSValueConst,
    prop: [*:0]const u8,
    val: JSValue,
    flags: c_int,
) c_int;

/// `JS_PROP_C_W_E`, the flags `quickjs.h` suggests when in doubt.
pub const JS_PROP_C_W_E: c_int = (1 << 0) | (1 << 1) | (1 << 2);

/// `JS_Call`: `argc` is an `int` and `argv` may be null when `argc` is 0.
pub extern fn JS_Call(
    ctx: ?*JSContext,
    func_obj: JSValueConst,
    this_obj: JSValueConst,
    argc: c_int,
    argv: ?[*]const JSValueConst,
) JSValue;

// ---------------------------------------------------------------------------
// C functions (the bridge callback)
// ---------------------------------------------------------------------------

/// `typedef JSValue JSCFunction(JSContext *, JSValueConst, int, JSValueConst *)`.
pub const JSCFunction = *const fn (
    ctx: ?*JSContext,
    this_val: JSValueConst,
    argc: c_int,
    argv: [*]const JSValueConst,
) callconv(.c) JSValue;

/// `JSCFunctionEnum.JS_CFUNC_generic`, the only prototype this binding uses.
pub const JS_CFUNC_generic: c_int = 0;

/// `JS_NewCFunction2` is exported; `JS_NewCFunction` is a `static inline`
/// wrapper around it and so does not exist in the archive.
pub extern fn JS_NewCFunction2(
    ctx: ?*JSContext,
    func: JSCFunction,
    name: [*:0]const u8,
    length: c_int,
    cproto: c_int,
    magic: c_int,
) JSValue;

// ---------------------------------------------------------------------------
// The job queue
// ---------------------------------------------------------------------------
//
// Pi drains the queue itself, one job at a time, so the interrupt handler gets
// polled between jobs (`vm.js:197-211`). `JS_IsJobPending` is public in
// quickjs-ng v0.18.0 (`quickjs.h`), so the loop can stop before asking for the
// next job instead of using `JS_ExecutePendingJob`'s 0 as the condition.

pub extern fn JS_IsJobPending(rt: ?*JSRuntime) bool;
/// Runs one job. Returns 1 when a job ran, 0 when none was pending and -1 with a
/// pending exception when the job threw. `pctx` receives the job's context.
pub extern fn JS_ExecutePendingJob(rt: ?*JSRuntime, pctx: ?*?*JSContext) c_int;

// ---------------------------------------------------------------------------
// Evaluation and conversion
// ---------------------------------------------------------------------------

pub extern fn JS_Eval(
    ctx: ?*JSContext,
    input: [*]const u8,
    input_len: usize,
    filename: [*:0]const u8,
    eval_flags: c_int,
) JSValue;

pub extern fn JS_ToInt32(ctx: ?*JSContext, pres: *i32, val: JSValueConst) c_int;
pub extern fn JS_ToFloat64(ctx: ?*JSContext, pres: *f64, val: JSValueConst) c_int;
pub extern fn JS_FreeValue(ctx: ?*JSContext, v: JSValue) void;

// ---------------------------------------------------------------------------
// Exceptions
// ---------------------------------------------------------------------------

/// Takes the pending exception out of the context (transfers ownership).
pub extern fn JS_GetException(ctx: ?*JSContext) JSValue;
/// True when the value is an `Error` (any of its subclasses included).
pub extern fn JS_IsError(val: JSValueConst) bool;
/// True when the pending error is one JS may not catch: quickjs marks every
/// `InternalError` that way, which is how `InternalError: out of memory` and
/// `InternalError: interrupted` escape `try { } catch { }`.
pub extern fn JS_IsUncatchableError(val: JSValueConst) bool;

/// The throw helpers the bridge uses to refuse a call from inside the VM
/// (`JS_ThrowError` is not exported at v0.18.0; these three are). Variadic, so
/// the format is always a literal and the arguments are always scalars.
pub extern fn JS_ThrowTypeError(ctx: ?*JSContext, fmt: [*:0]const u8, ...) JSValue;
pub extern fn JS_ThrowRangeError(ctx: ?*JSContext, fmt: [*:0]const u8, ...) JSValue;
pub extern fn JS_ThrowInternalError(ctx: ?*JSContext, fmt: [*:0]const u8, ...) JSValue;

pub extern fn JS_ToCStringLen2(
    ctx: ?*JSContext,
    plen: ?*usize,
    val: JSValueConst,
    cesu8: bool,
) ?[*:0]const u8;
pub extern fn JS_FreeCString(ctx: ?*JSContext, ptr: ?[*:0]const u8) void;

// ---------------------------------------------------------------------------
// Allocator accounting (the leak test)
// ---------------------------------------------------------------------------
//
// pz gives quickjs-ng no custom allocator yet: `JS_NewRuntime` uses the C
// library's malloc/free (plan §3.3 rules out `JS_NewRuntime2` for now). The way
// to prove a runtime frees what it allocated is therefore the engine's own
// accounting, `JS_ComputeMemoryUsage`, measured at the same point of identical
// iterations — any per-iteration leak shows up as a growing count.

/// `JSMemoryUsage` from `quickjs.h`, in declaration order.
pub const JSMemoryUsage = extern struct {
    malloc_size: i64,
    malloc_limit: i64,
    memory_used_size: i64,
    malloc_count: i64,
    memory_used_count: i64,
    atom_count: i64,
    atom_size: i64,
    str_count: i64,
    str_size: i64,
    obj_count: i64,
    obj_size: i64,
    prop_count: i64,
    prop_size: i64,
    shape_count: i64,
    shape_size: i64,
    js_func_count: i64,
    js_func_size: i64,
    js_func_code_size: i64,
    js_func_pc2line_count: i64,
    js_func_pc2line_size: i64,
    c_func_count: i64,
    array_count: i64,
    fast_array_count: i64,
    fast_array_elements: i64,
    binary_object_count: i64,
    binary_object_size: i64,
};

pub extern fn JS_ComputeMemoryUsage(rt: ?*JSRuntime, s: *JSMemoryUsage) void;

// ---------------------------------------------------------------------------
// Small helpers over the raw API
// ---------------------------------------------------------------------------

pub const EvalError = error{
    /// `JS_NewRuntime` or `JS_NewContext` returned NULL.
    OutOfMemory,
    /// The script threw, or the engine raised an exception (syntax error, OOM…).
    JSException,
    /// The eval result is not a number (`JS_ToFloat64` refused it).
    NotANumber,
};

/// Evaluates `src` as global code and returns the raw result. The caller owns
/// the value and must `JS_FreeValue` it (an exception value is a no-op there;
/// the pending exception stays in the context until `takeExceptionText`).
pub fn eval(ctx: *JSContext, src: []const u8, filename: [:0]const u8) JSValue {
    return JS_Eval(ctx, src.ptr, src.len, filename.ptr, JS_EVAL_TYPE_GLOBAL);
}

/// Evaluates `src` and returns its value as a number.
///
/// On a JS exception the exception value is dropped (no leak) and
/// `error.JSException` is returned; on any other failure the value is freed and
/// the matching error is returned. This is the CM-1 smoke path:
/// `evalNumber(ctx, "1+1")` is 2.
pub fn evalNumber(ctx: *JSContext, src: []const u8) EvalError!f64 {
    const v = eval(ctx, src, "codemode-smoke.js");
    if (isException(v)) {
        releaseException(ctx);
        return error.JSException;
    }
    defer JS_FreeValue(ctx, v);
    var out: f64 = 0;
    if (JS_ToFloat64(ctx, &out, v) < 0) {
        // JS_ToFloat64 raised (a Symbol, a BigInt, a throwing `valueOf`).
        releaseException(ctx);
        return error.NotANumber;
    }
    return out;
}

/// Discards the pending exception without inspecting it.
pub fn releaseException(ctx: *JSContext) void {
    const exc = JS_GetException(ctx);
    JS_FreeValue(ctx, exc);
}

/// Copies the pending exception's `String()` into `buf` and returns the slice.
///
/// The text is what quickjs prints for an error (`"SyntaxError: unexpected
/// token"`); it is copied into the caller's buffer because the C string is
/// freed here. An empty slice means the exception had no printable form.
pub fn takeExceptionText(ctx: *JSContext, buf: []u8) []const u8 {
    const exc = JS_GetException(ctx);
    defer JS_FreeValue(ctx, exc);
    var len: usize = 0;
    const cstr = JS_ToCStringLen2(ctx, &len, exc, false) orelse {
        // JS_ToCStringLen2 threw a secondary exception; drop it too.
        releaseException(ctx);
        return buf[0..0];
    };
    defer JS_FreeCString(ctx, cstr);
    const text = cstr[0..len];
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}
