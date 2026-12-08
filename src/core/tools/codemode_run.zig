//! CM-7: Pi 1.4.0's `codemode` entry and its executor — one `tools.Call` in, one `tools.Result`
//! out.
//!
//! Pi source: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js`
//! (`executeCodemode` :430-579 end to end, `ARGS_PREVIEW_CHARS` :12, `ERROR_PREVIEW_CHARS` :13,
//! `truncateText` :73-75, `previewArgs` :76-84, `textOf` :85-91, `isStoreEntryData`/`readCodemodeStore`
//! :227-246, `valueText` :252-256, the `codemode-store` entry :546-550, the cancelled calls
//! :540-544), `.pi-ref/1.4.0/pi-codemode/dist/source.js` (`parseCodemodeSource` :78-97,
//! `parseOptions` :37-72, `CODEMODE_OPTIONS_PREFIX` :10) and `.../runtime/execution.js` (`execute`
//! :419-436, `close` :489-492). Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.1, §1.4, §1.5 and
//! package CM-7 (finding F5).
//!
//! `run` is Pi's host half, in Pi's order: parse the `// @options:` line, publish `{calls:[]}`,
//! render the prelude's tool table, start the VM, serve every nested call (CM-5's `bridge.serve`
//! with a recorder in front of the loop's dispatcher so each call becomes a `details.calls` record
//! and is published while it runs), keep the store entry a successful run asks for, render the
//! result through CM-4's `render.assemble`, apply pz's per-tool byte budget, and return the text with
//! `details.calls` and `is_error`.
//!
//! **F5, what a failed script is.** Pi returns `{content, details, isError: true}` for a script that
//! threw, timed out or aborted — a *result* that keeps the output it produced. pz's `tools.Result`
//! expresses that as `final = .ok` (the tool ran) plus `is_error = true`, because `resultOut` reads
//! the text from `final`'s `.ok` arm: a `.failed` final would replace the script's output with one
//! error line. `src/core/loop.zig` therefore derives the model-facing `is_err` from
//! `run_res.is_error or run_res.final != .ok`. A **source** error (empty code, a bad `@options`
//! line) is thrown by Pi before the sandbox exists and becomes an error result whose text is the
//! message alone, which is `final = .failed`.
//!
//! **What this file does not own.** The engine (CM-2), the prelude (CM-6), the declarations (CM-3),
//! the result text (CM-4), the bridge's `toScriptValue` (CM-5) and the discovery globals (CM-6).
//! Registering the tool, `codemode.mode`, `autoEnableCodemode` and the D-11 flip are CM-8's; the Pi
//! profile's wiring and the TUI row are CM-9's. `Handler` below is the dispatch they register.
//!
//! Decision D-5a: no worker thread. The VM runs on the loop thread and nested calls are served
//! synchronously, so `Recorder` may keep a pointer into `State` for the duration of `run`.
//!
//! **Three measured divergences**, all invisible to the model:
//! * Pi's `durationMs` is `performance.now()`'s fraction of a millisecond; pz's clock reads
//!   milliseconds, so the record carries a whole number.
//! * Pi's call record starts as `<toolCallId>/?` and is replaced by the nested call's own id
//!   (`execute.js:463,470`). pz's loop frees its `nested-<n>` id with the call, and a `tools.Result`
//!   carries no id, so the placeholder stays. `details.calls[].name` and `.status` — what the TUI
//!   row and CM-9's end-to-end test read — are exact.
//! * a `@options` line that is not valid JSON names the parser's error where Pi appends V8's
//!   (`source.js:46`). Pi's prefix and its five other messages are byte-exact.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");
const codemode = @import("codemode.zig");
const catalogue_mod = @import("codemode_catalogue.zig");
const pi_exec = @import("pi_exec.zig");
const bridge = @import("../codemode/bridge.zig");
const engine_mod = @import("../codemode/engine.zig");
const globals_mod = @import("../codemode/globals.zig");
const jsjson = @import("../jsjson.zig");
const jstext = @import("../jstext.zig");
const render = @import("../codemode/render.zig");
const store_mod = @import("../codemode/store.zig");
const types = @import("../codemode/types.zig");

/// `CODEMODE_TOOL_NAME` (`tool.js:32`): the registry row CM-8 publishes and the name the executor's
/// `Handler` answers.
pub const tool_name = codemode.CODEMODE_TOOL_NAME;
/// `ARGS_PREVIEW_CHARS` (`execute.js:12`): the longest arguments preview a call record keeps.
pub const ARGS_PREVIEW_CHARS: usize = 200;
/// `ERROR_PREVIEW_CHARS` (`execute.js:13`): the longest error preview a call record keeps.
pub const ERROR_PREVIEW_CHARS: usize = 500;
/// `CODEMODE_OPTIONS_PREFIX` (`source.js:10`).
pub const CODEMODE_OPTIONS_PREFIX = "// @options:";
/// `SUPPORTED_FIELDS_TEXT` (`source.js:12`): the field list Pi's messages name.
const supported_fields_text = "`max_output_tokens` and `timeout_ms`";
/// `MAX_TIMEOUT_MS` (`source.js:14`): `setTimeout`'s largest delay, which bounds `timeout_ms`.
pub const MAX_TIMEOUT_MS: u64 = 2_147_483_647;
/// `Number.MAX_SAFE_INTEGER`, the upper bound of `Number.isSafeInteger`.
const max_safe_integer: i64 = 9_007_199_254_740_991;
/// `writeOutputFile("pi-codemode", …)` (`execute.js:337,366`): the prefix of a run's output files.
pub const OUTPUT_FILE_PREFIX = "pi-codemode";
/// `default_max_bytes` of a pz tool (`builtin.zig:41`): the out budget a codemode entry uses until
/// CM-8 publishes the real `Tool.OutSpec`.
pub const default_max_bytes: usize = 64 * 1024;

// ---------------------------------------------------------------------------------------------
// The source format (`source.js`)
// ---------------------------------------------------------------------------------------------

/// The options a script's optional first line carried (`source.js:37-72`), in `render.Assembly`'s
/// units: estimated output tokens and milliseconds.
pub const SourceOptions = struct {
    /// `options.maxOutputTokens`; null is Pi's `sourceOptions.maxOutputTokens ?? DEFAULT`.
    max_output_tokens: ?usize = null,
    /// `options.timeoutMs`; null means **no deadline**, Pi's default (plan finding F4).
    timeout_ms: ?u64 = null,
};

/// `parseCodemodeSource`'s result: the script and its options, or the message Pi's
/// `CodemodeSourceError` carries. An error message is allocated by the caller's allocator.
pub const Source = union(enum) {
    ok: Body,
    err: []u8,

    pub const Body = struct {
        /// The script as the VM evaluates it. A stripped options line leaves the leading newline in
        /// place, so reported line numbers still match what the model wrote (`source.js:92`).
        code: []const u8,
        options: SourceOptions = .{},
    };
};

/// `parseCodemodeSource` (`source.js:78-97`): split the optional first-line `// @options: {...}`
/// from the script, and refuse empty input, invalid options and an options line that is not the
/// first — which would otherwise be ignored without notice.
pub fn parseSource(a: std.mem.Allocator, input: []const u8) std.mem.Allocator.Error!Source {
    if (jstext.trim(input).len == 0) {
        return .{ .err = try a.dupe(u8, "Expected JavaScript source text (non-empty). Provide JS only, optionally with a first line `// @options: {\"max_output_tokens\": 1000}`.") };
    }
    // `lines.findIndex((line, index) => index > 0 && line.trimStart().startsWith(prefix))`.
    var misplaced: ?usize = null;
    {
        var lines = std.mem.splitScalar(u8, input, '\n');
        var index: usize = 0;
        while (lines.next()) |line| : (index += 1) {
            if (index == 0) continue;
            if (std.mem.startsWith(u8, jsTrimStart(line), CODEMODE_OPTIONS_PREFIX)) {
                misplaced = index;
                break;
            }
        }
    }
    if (misplaced) |index| {
        return .{ .err = try std.fmt.allocPrint(a, "The {s} line must be the first line of the input; found one on line {d}", .{ CODEMODE_OPTIONS_PREFIX, index + 1 }) };
    }

    const newline = std.mem.indexOfScalar(u8, input, '\n');
    const first_raw = if (newline) |at| input[0..at] else input;
    // `lines[0].replace(/\r$/, "")`: a CRLF first line keeps no carriage return.
    const first_line = if (first_raw.len != 0 and first_raw[first_raw.len - 1] == '\r') first_raw[0 .. first_raw.len - 1] else first_raw;
    const trimmed = jsTrimStart(first_line);
    if (!std.mem.startsWith(u8, trimmed, CODEMODE_OPTIONS_PREFIX)) return .{ .ok = .{ .code = input } };

    const code = if (newline) |at| input[at..] else "";
    if (jstext.trim(code).len == 0) {
        return .{ .err = try a.dupe(u8, "The @options line must be followed by JavaScript source on subsequent lines") };
    }
    const directive = jstext.trim(trimmed[CODEMODE_OPTIONS_PREFIX.len..]);
    switch (try parseOptions(a, directive)) {
        .err => |message| return .{ .err = message },
        .ok => |options| return .{ .ok = .{ .code = code, .options = options } },
    }
}

/// What `parseOptions` decided: the options, or the message Pi's `CodemodeSourceError` carries.
const Directive = union(enum) { ok: SourceOptions, err: []u8 };

/// `parseOptions` (`source.js:37-72`): the directive's JSON, checked field by field in Pi's order.
fn parseOptions(a: std.mem.Allocator, directive: []const u8) std.mem.Allocator.Error!Directive {
    if (directive.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "@options must be a JSON object with supported fields {s}", .{supported_fields_text}) };
    }
    var parsed = std.json.parseFromSlice(std.json.Value, a, directive, .{}) catch |err| {
        // Pi appends JSON.parse's own V8 message (`source.js:46`); pz names the parser's error
        // instead. The prefix, which is what a model acts on, is Pi's.
        return .{ .err = try std.fmt.allocPrint(a, "@options must be valid JSON with supported fields {s}: {s}", .{ supported_fields_text, @errorName(err) }) };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .err = try std.fmt.allocPrint(a, "@options must be a JSON object with supported fields {s}", .{supported_fields_text}) };
    }
    const object = parsed.value.object;
    var keys = object.iterator();
    while (keys.next()) |field| {
        if (std.mem.eql(u8, field.key_ptr.*, "max_output_tokens")) continue;
        if (std.mem.eql(u8, field.key_ptr.*, "timeout_ms")) continue;
        return .{ .err = try std.fmt.allocPrint(a, "@options only supports {s}; got `{s}`", .{ supported_fields_text, field.key_ptr.* }) };
    }
    var options = SourceOptions{};
    if (object.get("max_output_tokens")) |value| {
        const number = safeInteger(value) orelse return .{ .err = try a.dupe(u8, "@options field `max_output_tokens` must be a non-negative safe integer") };
        options.max_output_tokens = std.math.cast(usize, number) orelse std.math.maxInt(usize);
    }
    if (object.get("timeout_ms")) |value| {
        const number = safeInteger(value);
        if (number == null or number.? == 0 or number.? > MAX_TIMEOUT_MS) {
            return .{ .err = try std.fmt.allocPrint(a, "@options field `timeout_ms` must be a positive integer up to {d}", .{MAX_TIMEOUT_MS}) };
        }
        options.timeout_ms = number.?;
    }
    return .{ .ok = options };
}

/// `Number.isSafeInteger(value) && value >= 0`. A JSON `1.0` or `1e3` is a JavaScript number that
/// `Number.isSafeInteger` accepts, so an integral float is not a rejection.
fn safeInteger(value: std.json.Value) ?u64 {
    switch (value) {
        .integer => |number| {
            if (number < 0 or number > max_safe_integer) return null;
            return @intCast(number);
        },
        .float => |number| {
            if (!std.math.isFinite(number)) return null;
            if (number != @trunc(number)) return null;
            if (number < 0 or number > @as(f64, @floatFromInt(max_safe_integer))) return null;
            return @intFromFloat(number);
        },
        else => return null,
    }
}

/// `String.prototype.trimStart` over UTF-8.
fn jsTrimStart(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        if (len > text.len - start) break;
        const cp = std.unicode.utf8Decode(text[start..][0..len]) catch break;
        if (!jstext.space(cp)) break;
        start += len;
    }
    return text[start..];
}

// ---------------------------------------------------------------------------------------------
// The handler a registry row points at (`tool.js:270`)
// ---------------------------------------------------------------------------------------------

/// Where the entry reads the script from (Pi's `params.code`, `execute.js:462`). The Pi-profile loop
/// hands the validated `{code}` object over as `tools.Call.pi_args`; CM-8 may instead add a
/// `tools.Call.Args` arm for `.codemode` and pass a reader of its own.
pub const CodeOf = *const fn (call: tools.Call) []const u8;

/// The `{code}` argument of a Pi-profile `tools.Call`. A missing or non-string code is `""`, which
/// fails with Pi's empty-source message before a VM exists.
pub fn piCode(call: tools.Call) []const u8 {
    const value = call.pi_args orelse return "";
    if (value != .object) return "";
    const code = value.object.get("code") orelse return "";
    if (code != .string) return "";
    return code.string;
}

/// CM-9: Pi's `params.code` from the call's arguments. The Pi-profile loop parses the validated
/// `{code}` into `Call.Args.codemode` (`parsePiValue`), so that arm is the script; a caller that
/// filled only `pi_args` (CM-7's own tests) still reads the same string.
pub fn callCode(call: tools.Call) []const u8 {
    return switch (call.args) {
        .codemode => |args| args.code,
        else => piCode(call),
    };
}

/// The `codemode` entry's dispatch: Pi's `tool.execute` (`tool.js:270`) reduced to the call — fill
/// the per-call inputs in from the `tools.Call`, then run the executor. Registration, the
/// description and the `codemode.mode` shaping are CM-8's; this is the behaviour it points at.
pub const Handler = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), dispatchRun).vt },
    /// Everything a run needs that does not change between calls; `call_id`, `at_ms`, `code`,
    /// `nested` and `cancel` are filled in from the call.
    base: Options,
    /// Pi's `params.code`. Overridable so an entry with its own argument carrier can read it.
    code_of: CodeOf = piCode,

    fn dispatchRun(self: *Handler, call: tools.Call, sink: *tools.Sink) anyerror!tools.Result {
        return self.runCall(call, sink);
    }

    pub fn runCall(self: *Handler, call: tools.Call, sink: *tools.Sink) anyerror!tools.Result {
        var opts = self.base;
        opts.call_id = call.id;
        opts.at_ms = call.at_ms;
        opts.cancel = call.cancel;
        opts.code = self.code_of(call);
        opts.nested = if (call.context) |ctx|
            (if (ctx.nested) |nested| @constCast(nested) else null)
        else
            null;
        // CM-9: Pi's `onUpdate` (`execute.js:445-447`) is how the TUI row's call lines update while
        // the script runs: every snapshot the executor publishes becomes a `tools.Event.update`,
        // which the loop forwards and the TUI applies to the row.
        var updates = SinkUpdate{ .sink = sink, .call_id = call.id };
        opts.on_update = &updates.update;
        return run(opts);
    }
};

/// The bridge from the executor's `Options.on_update` to the sink the tool was dispatched with: Pi's
/// `onUpdate({ content: [], details })` becomes `tools.Event.update`, and `details` is the payload.
const SinkUpdate = struct {
    update: Update = .{ .vt = &Update.Bind(@This(), publish).vt },
    sink: *tools.Sink,
    call_id: []const u8,

    fn publish(self: *SinkUpdate, details_json: []const u8) anyerror!void {
        return self.sink.push(.{ .update = .{
            .call_id = self.call_id,
            .details_json = details_json,
        } });
    }
};

// ---------------------------------------------------------------------------------------------
// The executor (`executeCodemode`, `execute.js:430-579`)
// ---------------------------------------------------------------------------------------------

/// Pi's `onUpdate` (`execute.js:445-447`): `onUpdate?.({ content: [], details: snapshot() })`. The
/// details JSON is `{"calls":[…]}` and is valid only for the call.
pub const Update = struct {
    vt: *const Vt,

    pub const Vt = struct {
        publish: *const fn (self: *Update, details_json: []const u8) anyerror!void,
    };

    pub fn publish(self: *Update, details_json: []const u8) anyerror!void {
        return self.vt.publish(self, details_json);
    }

    pub fn Bind(comptime T: type, comptime publish_fn: fn (*T, []const u8) anyerror!void) type {
        return struct {
            pub const vt = Vt{ .publish = publishFn };
            fn publishFn(u: *Update, details_json: []const u8) anyerror!void {
                const self: *T = @fieldParentPtr("update", u);
                return publish_fn(self, details_json);
            }
        };
    }
};

/// Pi's `options.appendEntry(CODEMODE_STORE_ENTRY_TYPE, { set, delete })`
/// (`execute.js:546-550`): one custom session entry, appended only by a run that succeeded and only
/// when it wrote something. pz's session writer is CM-9's to wire; the executor calls the hook.
pub const AppendEntry = struct {
    vt: *const Vt,

    pub const Vt = struct {
        append: *const fn (self: *AppendEntry, entry_type: []const u8, data_json: []const u8) anyerror!void,
    };

    pub fn append(self: *AppendEntry, entry_type: []const u8, data_json: []const u8) anyerror!void {
        return self.vt.append(self, entry_type, data_json);
    }

    pub fn Bind(comptime T: type, comptime append_fn: fn (*T, []const u8, []const u8) anyerror!void) type {
        return struct {
            pub const vt = Vt{ .append = appendFn };
            fn appendFn(e: *AppendEntry, entry_type: []const u8, data_json: []const u8) anyerror!void {
                const self: *T = @fieldParentPtr("append_entry", e);
                return append_fn(self, entry_type, data_json);
            }
        };
    }
};

/// One script run, as the entry sees it: the source, the tools a script may call, the loop's
/// nested dispatcher, the cancel flag of the tool call, the branch's store, and Pi's hooks.
pub const Options = struct {
    alloc: std.mem.Allocator,
    /// Pi's `toolCallId` (`execute.js:430`): the prefix of a call record's id.
    call_id: []const u8 = "",
    /// The call's start, which a `tools.Result` reports as both timestamps.
    at_ms: i64 = 0,
    /// `input.code` — the model's JavaScript, with the optional `// @options:` first line.
    code: []const u8 = "",
    /// The callable tools: the prelude's `tools.*`, `ALL_TOOLS`, `searchTools`' corpus.
    catalogue: *const catalogue_mod.Catalogue,
    /// The loop's dispatcher (`tools.Call.Context.nested`). Null means a script can call nothing,
    /// which is Pi's answer to a run with no session context (`execute.js:448`).
    nested: ?*tools.Nested = null,
    /// The codemode tool call's own cancellation (`tools.Call.cancel`); the engine polls it, and
    /// every nested call combines it with its own.
    cancel: ?*tools.CancelSrc = null,
    /// The `codemode-store` entries of the branch, root first (Pi's `readCodemodeStore`,
    /// `execute.js:530`). The executor replays them into the prelude's `store`/`load`.
    store_entries: []const store_mod.Entry = &.{},
    /// Where truncated output and images are written. Null writes into the OS temp directory, as
    /// Pi's `writeOutputFile` does.
    files: ?render.OutputFiles = null,
    /// Pi's `options.appendEntry`.
    append_entry: ?*AppendEntry = null,
    /// Pi's `onUpdate`.
    on_update: ?*Update = null,
    /// The tool's own out budget (`tools.Tool.OutSpec.max_bytes`), applied after Pi's own
    /// truncation.
    max_bytes: usize = default_max_bytes,
    /// Injected clock: the wall time in the header, the deadline, and the calls' durations.
    clock: ?*engine_mod.Clock = null,
    limits: engine_mod.Limits = .{},
    caps: engine_mod.Caps = .{},
    /// Offer `searchTools`/`describeTool`/`describeNamespace` (`execute.js:512-515`).
    discovery: bool = true,
    /// A test's prelude instead of the embedded one (CM-2's `Engine.Options.prelude_source`).
    /// Production never sets it: it is how a test proves that a payload the host cannot serve is a
    /// `sandbox` failure rather than a panic (plan hard rule 5).
    prelude_source: ?[:0]const u8 = null,
};

/// Runs one script. Never fails for a script that threw, timed out, was aborted or broke the bridge:
/// those are results (Pi's `{ok: false}`), rendered with `Script error:` and reported as a failure to
/// the model through `is_error`. Only allocation failure (and an engine that cannot exist) is an
/// error.
pub fn run(opts: Options) !tools.Result {
    const a = opts.alloc;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    const started_ms = nowMs(opts.clock);
    switch (try parseSource(aa, opts.code)) {
        // Pi's `CodemodeSourceError` is thrown before the sandbox exists, so the model sees its
        // message and nothing else.
        .err => |message| return sourceError(a, opts, message),
        .ok => |body| return execute(opts, body, started_ms, aa),
    }
}

/// The error result a source that does not parse produces: Pi's message as the whole text, no
/// header and no output, with `isError: true` (pi-agent-core's `createErrorToolResult`).
fn sourceError(a: std.mem.Allocator, opts: Options, message: []const u8) !tools.Result {
    const text = try a.dupe(u8, message);
    errdefer a.free(text);
    const out = try a.alloc(tools.Output, 1);
    errdefer a.free(out);
    out[0] = .{
        .call_id = opts.call_id,
        .seq = 0,
        .at_ms = opts.at_ms,
        .stream = .stdout,
        .chunk = text,
        .owned = true,
    };
    return .{
        .call_id = opts.call_id,
        .started_at_ms = opts.at_ms,
        .ended_at_ms = opts.at_ms,
        .out = out,
        .out_owned = true,
        .is_error = true,
        // `failed.msg` is borrowed (every other `tools.Result` does the same), so it points at the
        // chunk the result owns and lives exactly as long as the result does.
        .final = .{ .failed = .{ .kind = .internal, .msg = text } },
        .allocator = a,
    };
}

fn execute(opts: Options, body: Source.Body, started_ms: i64, aa: std.mem.Allocator) !tools.Result {
    const a = opts.alloc;
    var wall = WallClock{};
    const clock: *engine_mod.Clock = opts.clock orelse &wall.clock;

    var state = State{ .alloc = aa, .opts = opts };
    // Pi publishes the empty call list before the VM starts, so the row's timer starts with the
    // script rather than with its first call (`execute.js:446-447`).
    state.publishQuiet();

    const tools_json = try bridge.toolsJson(aa, opts.catalogue);
    // Pi always offers the discovery globals, even to a script that cannot call a tool
    // (`execute.js:512-515`); `models.*` is deferred (plan finding F8 / D-5b).
    const globals_json = try globals_mod.discoveryJson(aa);
    const store_json = try store_mod.replay(aa, opts.store_entries);

    var engine_cancel = EngineCancel{ .src = opts.cancel };
    var engine = try engine_mod.Engine.init(aa, .{
        .limits = opts.limits,
        .caps = opts.caps,
        .clock = clock,
        .cancel = &engine_cancel.cancel,
        .timeout_ms = body.options.timeout_ms,
        .tools_json = tools_json,
        .globals_json = globals_json,
        .store_json = store_json,
        .prelude_source = opts.prelude_source,
    });
    defer engine.deinit();

    var discovery = globals_mod.Discovery.init(opts.catalogue);
    var recorder = Recorder{
        .nested = .{ .vt = &tools.Nested.Bind(Recorder, Recorder.runFn).vt },
        .inner = opts.nested,
        .state = &state,
        .clock = clock,
    };

    var ok = false;
    var failure: ?types.Failure = null;
    try engine.start(body.code);
    if (bridge.serve(&engine, &recorder.nested, .{
        .catalogue = opts.catalogue,
        .discovery = if (opts.discovery) &discovery else null,
    }, opts.cancel)) |_| {
        const report = engine.report();
        ok = report.ok;
        failure = report.failure;
    } else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // The bridge or a nested call broke the run. Pi's `crash`/`BridgeError` is a `sandbox`
        // failure, and the output the script already produced still counts (hard rule 5).
        const report = engine.report();
        ok = false;
        failure = report.failure orelse .{
            .kind = .sandbox,
            .message = try std.fmt.allocPrint(aa, "Sandbox bridge broken: {s}", .{@errorName(err)}),
        };
    }

    // Pi: "Calls still marked running were cut off by the script ending, a timeout, or an abort"
    // (`execute.js:540-544`), and a call the prelude issued that the host never answered was never
    // recorded at all here, so it becomes a cancelled record too.
    state.cancelRunning();
    try state.recordUnanswered(&engine);

    if (ok) {
        switch (try state.appendStore(&engine)) {
            .appended, .empty => {},
            .refused => |refused| {
                ok = false;
                failure = refused;
            },
        }
    }

    const elapsed: u64 = @intCast(@max(0, clock.nowMs() - started_ms));
    const files = opts.files orelse defaultOutputFiles();
    const rendered = try render.assemble(aa, .{
        .ok = ok,
        .failure = if (ok) null else failure,
        .value_json = if (ok) engine.report().value_json else null,
        .output = engine.outputItems(),
        .calls = state.calls.items,
        .elapsed_ms = elapsed,
        .max_output_tokens = body.options.max_output_tokens orelse render.DEFAULT_MAX_OUTPUT_TOKENS,
        .files = files,
    });

    // Pi's content array is text and image blocks in order; pz's `tools.Result` carries the text as
    // chunks and the images beside them, so an image still breaks the text it sat between.
    var chunks: std.ArrayList(tools.Output) = .empty;
    errdefer chunks.deinit(a);
    var images: std.ArrayList(tools.Result.Image) = .empty;
    errdefer images.deinit(a);
    for (rendered.items) |item| switch (item) {
        .text, .console => |text| try chunks.append(a, .{
            .call_id = opts.call_id,
            .seq = @intCast(chunks.items.len),
            .at_ms = opts.at_ms,
            .stream = .stdout,
            .chunk = try a.dupe(u8, text),
            .owned = true,
        }),
        .image => |image| try images.append(a, .{
            .mime_type = try a.dupe(u8, image.mime_type),
            .data = try a.dupe(u8, image.data),
        }),
    };
    try applyByteBudget(a, &chunks, opts.call_id, opts.at_ms, opts.max_bytes);

    return .{
        .call_id = opts.call_id,
        .started_at_ms = opts.at_ms,
        .ended_at_ms = opts.at_ms,
        .out = try chunks.toOwnedSlice(a),
        .out_owned = true,
        .details_json = try detailsJson(a, state.calls.items, rendered.full_output_path),
        .details_owned = true,
        // A failed script is a *result* that keeps its output (finding F5); `final` stays `.ok` so
        // `resultOut` returns the rendered text, and the loop's `is_err` reads this flag.
        .is_error = !ok,
        .images = try images.toOwnedSlice(a),
        .images_owned = true,
        .final = .{ .ok = .{ .code = if (ok) 0 else 1 } },
        .allocator = a,
    };
}

// ---------------------------------------------------------------------------------------------
// The call records (`details.calls`)
// ---------------------------------------------------------------------------------------------

/// One run's mutable state: the records, and the hooks that watch them. Stack-local to `execute`,
/// which is why `Recorder` may hold a pointer to it (decision D-5a).
const State = struct {
    alloc: std.mem.Allocator,
    opts: Options,
    calls: std.ArrayList(types.CallRecord) = .empty,

    fn deinit(self: *State) void {
        self.calls.deinit(self.alloc);
    }

    fn publish(self: *State) !void {
        const hook = self.opts.on_update orelse return;
        const snapshot = try detailsJson(self.alloc, self.calls.items, null);
        defer self.alloc.free(snapshot);
        try hook.publish(snapshot);
    }

    /// Pi's `publish()` is `onUpdate?.({…})`: a notification, not a step of the run, so a hook that
    /// fails does not fail the script.
    fn publishQuiet(self: *State) void {
        self.publish() catch {};
    }

    /// Pi's `for (const call of calls) if (call.status === "running") call.status = "cancelled"`.
    fn cancelRunning(self: *State) void {
        for (self.calls.items) |*call| {
            if (call.status == .running) call.status = .cancelled;
        }
    }

    /// A nested request the prelude issued and the host never answered: the engine's queue still
    /// holds it, so Pi's record (created when the call was made) is a cancelled one.
    fn recordUnanswered(self: *State, engine: *engine_mod.Engine) !void {
        for (engine.calls.items) |call| {
            if (call.target != .tool) continue;
            try self.calls.append(self.alloc, .{
                .id = try std.fmt.allocPrint(self.alloc, "{s}/?", .{self.opts.call_id}),
                .name = try self.alloc.dupe(u8, call.name),
                .args_preview = try truncateText(self.alloc, call.args_json orelse "{}", ARGS_PREVIEW_CHARS),
                .status = .cancelled,
            });
        }
    }

    /// `execute.js:546-550`: a successful run appends one `codemode-store` entry when it wrote
    /// something, and nothing when it did not. A write the session refuses fails the run; a payload
    /// the VM should never have sent is a bridge failure (`Script sandbox failed: …`).
    fn appendStore(self: *State, engine: *engine_mod.Engine) !AppendOutcome {
        const writes_json = engine.report().writes_json orelse "[]";
        switch (try store_mod.parseWrites(self.alloc, writes_json)) {
            .invalid => |invalid| return .{ .refused = .{
                .kind = .sandbox,
                .message = try store_mod.describe(self.alloc, invalid),
            } },
            .writes => |writes| {
                if (writes.set.len == 0 and writes.delete.len == 0) return .empty;
                const hook = self.opts.append_entry orelse return .empty;
                const data = try store_mod.encodeWrites(self.alloc, writes);
                defer self.alloc.free(data);
                hook.append(store_mod.CODEMODE_STORE_ENTRY_TYPE, data) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return .{ .refused = .{
                        .kind = .sandbox,
                        .message = try std.fmt.allocPrint(self.alloc, "{s}", .{@errorName(err)}),
                    } };
                };
                return .appended;
            },
        }
    }

    const AppendOutcome = union(enum) {
        /// The entry was appended.
        appended,
        /// Nothing was written.
        empty,
        /// The store payload or the session refused the entry.
        refused: types.Failure,
    };
};

/// The `tools.Nested` the bridge serves every call through: it records the call (Pi's
/// `sandboxTools[].execute`, `execute.js:456-481`) and then hands the request to the loop's own
/// dispatcher — same validation, path resolution, policy, approval and audit as a direct call.
const Recorder = struct {
    nested: tools.Nested,
    /// The loop's dispatcher (`tools.Call.Context.nested`); null when the run has no session.
    inner: ?*tools.Nested,
    state: *State,
    clock: *engine_mod.Clock,

    fn runFn(self: *Recorder, request: tools.Nested.Request) anyerror!tools.Nested.Outcome {
        return self.record(request);
    }

    fn record(self: *Recorder, request: tools.Nested.Request) anyerror!tools.Nested.Outcome {
        const a = self.state.alloc;
        const inner = self.inner orelse return error.NoSession;
        try self.state.calls.append(a, .{
            // `id: `${toolCallId}/?`` — replaced by the nested call's own id in Pi (`execute.js:463,470`);
            // pz's loop frees its id with the call, so the placeholder stays (see the module doc).
            .id = try std.fmt.allocPrint(a, "{s}/?", .{self.state.opts.call_id}),
            .name = try a.dupe(u8, request.name),
            .args_preview = try truncateText(a, request.args_json, ARGS_PREVIEW_CHARS),
            .status = .running,
        });
        const index = self.state.calls.items.len - 1;
        self.state.publishQuiet();

        const started_ms = self.clock.nowMs();
        const outcome = inner.run(request);
        const finished_ms = self.clock.nowMs();
        self.state.calls.items[index].duration_ms = @intCast(@max(0, finished_ms - started_ms));
        if (outcome) |result| {
            if (result.is_error) {
                // `record.status = callSignal.aborted ? "cancelled" : "error"` — the combined
                // script/deadline source the bridge hands every nested call.
                self.state.calls.items[index].status = if (request.cancel) |cancel|
                    (if (cancel.isCanceled()) .cancelled else .failed)
                else
                    .failed;
                const text = if (result.text.len != 0)
                    result.text
                else
                    try std.fmt.allocPrint(a, "Tool \"{s}\" failed", .{request.name});
                defer if (result.text.len == 0) a.free(text);
                self.state.calls.items[index].err = try truncateText(a, text, ERROR_PREVIEW_CHARS);
            } else {
                self.state.calls.items[index].status = .ok;
            }
        } else |err| {
            self.state.calls.items[index].status = .failed;
            self.state.calls.items[index].err = try truncateText(a, @errorName(err), ERROR_PREVIEW_CHARS);
        }
        self.state.publishQuiet();
        return outcome;
    }
};

/// `JSON.stringify({ calls })` with Pi's record fields and order (`execute.js:463-474,444`), plus
/// `fullOutputPath` when the run spilled its text (`execute.js:570-572`). Owned by `a`.
fn detailsJson(a: std.mem.Allocator, calls: []const types.CallRecord, full_output_path: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "{\"calls\":[");
    for (calls, 0..) |call, i| {
        if (i != 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"id\":");
        try appendJsonString(a, &out, call.id);
        try out.appendSlice(a, ",\"name\":");
        try appendJsonString(a, &out, call.name);
        try out.appendSlice(a, ",\"args\":");
        try appendJsonString(a, &out, call.args_preview);
        try out.appendSlice(a, ",\"status\":");
        try appendJsonString(a, &out, call.status.text());
        if (call.duration_ms) |duration| {
            var buffer: [24]u8 = undefined;
            try out.appendSlice(a, ",\"durationMs\":");
            try out.appendSlice(a, try std.fmt.bufPrint(&buffer, "{d}", .{duration}));
        }
        if (call.err) |message| {
            try out.appendSlice(a, ",\"error\":");
            try appendJsonString(a, &out, message);
        }
        try out.append(a, '}');
    }
    try out.append(a, ']');
    if (full_output_path) |path| {
        try out.appendSlice(a, ",\"fullOutputPath\":");
        try appendJsonString(a, &out, path);
    }
    try out.append(a, '}');
    return out.toOwnedSlice(a);
}

fn appendJsonString(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const quoted = jsjson.stringify(a, .{ .string = text }) catch try std.fmt.allocPrint(a, "\"{s}\"", .{text});
    defer a.free(quoted);
    try out.appendSlice(a, quoted);
}

/// `truncateText` (`execute.js:73-75`): `text.length > maxChars ? text.slice(0, maxChars - 3) + "…"`.
fn truncateText(a: std.mem.Allocator, text: []const u8, max_chars: usize) ![]u8 {
    if (utf16Length(text) <= max_chars) return a.dupe(u8, text);
    const head = jstext.utf16Prefix(a, text, max_chars - 3) catch return a.dupe(u8, text);
    defer a.free(head);
    return std.fmt.allocPrint(a, "{s}...", .{head});
}

/// `String.prototype.length` for a well-formed string; an invalid byte counts as one unit.
fn utf16Length(text: []const u8) usize {
    var units: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[at]) catch {
            units += 1;
            at += 1;
            continue;
        };
        if (len > text.len - at) {
            units += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(text[at..][0..len]) catch {
            units += 1;
            at += len;
            continue;
        };
        units += if (cp > 0xffff) 2 else 1;
        at += len;
    }
    return units;
}

// ---------------------------------------------------------------------------------------------
// pz's own limits
// ---------------------------------------------------------------------------------------------

/// The tool's `OutSpec.max_bytes`: Pi truncates to `max_output_tokens` estimated tokens inside
/// `render.assemble`, and pz then keeps at most `max_bytes` of that text, with the same
/// `truncated`/meta pair every other pz tool reports (`tools.shared.buildResult`).
fn applyByteBudget(a: std.mem.Allocator, chunks: *std.ArrayList(tools.Output), call_id: []const u8, at_ms: i64, max_bytes: usize) !void {
    var total: usize = 0;
    for (chunks.items) |chunk| total += chunk.chunk.len;
    if (total <= max_bytes) return;

    const full = try a.alloc(u8, total);
    defer a.free(full);
    var at: usize = 0;
    for (chunks.items) |chunk| {
        @memcpy(full[at..][0..chunk.chunk.len], chunk.chunk);
        at += chunk.chunk.len;
    }
    const truncated = tools.truncate.apply(full, max_bytes);

    for (chunks.items) |chunk| chunk.deinit(a);
    chunks.clearRetainingCapacity();
    try chunks.append(a, .{
        .call_id = call_id,
        .seq = 0,
        .at_ms = at_ms,
        .stream = .stdout,
        .chunk = try a.dupe(u8, truncated.chunk),
        .owned = true,
        .truncated = truncated.meta != null,
    });
    if (truncated.meta) |meta| {
        try chunks.append(a, .{
            .call_id = call_id,
            .seq = 1,
            .at_ms = at_ms,
            .stream = .meta,
            .chunk = try tools.truncate.metaJsonAlloc(a, .stdout, meta),
            .owned = true,
        });
    }
}

/// The clock a run reads when the caller injects none (`iog`'s wall clock, in milliseconds). The
/// engine reads it at most every 256 polls, and the header reads it twice per run.
const WallClock = struct {
    clock: engine_mod.Clock = .{ .vt = &engine_mod.Clock.Bind(@This(), nowMsFn).vt },

    fn nowMsFn(self: *@This()) i64 {
        _ = self;
        return iog.unixMilli();
    }
};

fn nowMs(clock: ?*engine_mod.Clock) i64 {
    var wall = WallClock{};
    const chosen: *engine_mod.Clock = clock orelse &wall.clock;
    return chosen.nowMs();
}

/// The engine's cancellation source reads the codemode tool call's own `tools.CancelSrc`. Two
/// vtables over one flag, as CM-5's bridge does for a nested call.
const EngineCancel = struct {
    cancel: engine_mod.Cancel = .{ .vt = &engine_mod.Cancel.Bind(@This(), isCanceled).vt },
    src: ?*tools.CancelSrc = null,

    fn isCanceled(self: *@This()) bool {
        const src = self.src orelse return false;
        return src.isCanceled();
    }
};

/// `writeOutputFile("pi-codemode", extension, data)` (`utils/output-files.js:19-24`): a new file in
/// the OS temp directory whose name is `<prefix>-<16 hex><extension>`. A failed write is a label on
/// the image or a `[Could not save the full output: …]` trailer, never a lost result.
pub fn defaultOutputFiles() render.OutputFiles {
    return .{ .ctx = null, .write = writeOutputFile };
}

fn writeOutputFile(_: ?*anyopaque, a: std.mem.Allocator, extension: []const u8, data: []const u8) std.mem.Allocator.Error!render.Saved {
    const path = writeOutputFilePath(a, extension) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(a, "{s}", .{@errorName(err)}) },
    };
    var file = createOutputFile(path) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(a, "{s}", .{@errorName(err)}) };
    };
    defer file.close(iog.get());
    iog.fileWriteAll(file, data) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(a, "{s}", .{@errorName(err)}) };
    };
    return .{ .path = path };
}

/// `join(tmpdir(), `${prefix}-${randomBytes(8).toString("hex")}${extension}`)`.
fn writeOutputFilePath(a: std.mem.Allocator, extension: []const u8) ![]u8 {
    const dir = try pi_exec.tempDir(a);
    defer a.free(dir);
    if (dir.len == 0) return error.NoTempDir;
    var id: [8]u8 = undefined;
    iog.randomBytes(&id);
    const hex = std.fmt.bytesToHex(id, .lower);
    const separator: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
    return std.fmt.allocPrint(a, "{s}{s}{s}-{s}{s}", .{ dir, separator, OUTPUT_FILE_PREFIX, hex, extension });
}

/// `writeFile(path, data, { mode: OUTPUT_FILE_MODE, flag: "wx" })` (`output-files.js:13,22`): only
/// the user may read an output file, and an existing path is never followed.
fn createOutputFile(path: []const u8) !std.Io.File {
    var flags: std.Io.Dir.CreateFileOptions = .{ .truncate = true, .exclusive = true };
    if (builtin.os.tag != .windows) flags.permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o600)));
    return iog.createFileAbsolute(path, flags);
}
