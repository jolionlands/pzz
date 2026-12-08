//! CM-7: the `codemode` entry and the executor.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.1 (the pipeline of one call), §1.4 (the host
//! half), §1.5 (`executeCodemode`) and package CM-7, including finding F5 — a failed script is an
//! error result that **keeps its output**. Selected with `zig build test -Dtest-filter=CM7`.
//!
//! Every test runs a real script in a real QuickJS context through `codemode_run.run`, with the real
//! Pi-profile registry behind `tools.Nested`, so the assertions are about Pi's own text and Pi's own
//! `details.calls`, not about a stub. `CM7 tool: a failed script is is_err for the model and keeps
//! its output` is the F5 test: it goes through `loop.runTool`, so the mapping in `src/core/loop.zig`
//! is what is measured.

const std = @import("std");
const iog = @import("iog");
const codemode_run = @import("../core/tools/codemode_run.zig");
const catalogue_mod = @import("../core/tools/codemode_catalogue.zig");
const engine_mod = @import("../core/codemode/engine.zig");
const render = @import("../core/codemode/render.zig");
const store_mod = @import("../core/codemode/store.zig");
const tools = @import("../core/tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const loop = @import("../core/loop.zig");

const testing = std.testing;

/// Pi's own tool order for a Pi-profile run, so the fixture registry is the shipped surface.
const pi_order: []const []const u8 = &.{ "read", "bash", "edit", "write", "grep", "find", "ls", "powershell", "todo_write", "todo_read" };

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

const NullSink = struct {
    sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: tools.Event) anyerror!void {}
};

fn opts(a: std.mem.Allocator, reg: tools.Registry, mode: *Mode, cwd: []const u8) loop.Opts {
    return .{
        .alloc = a,
        .sid = "cm7-session",
        .pi_turns = true,
        .cwd = cwd,
        .prompt = "test",
        .model = "cm7-model",
        .provider_label = "cm7-provider",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    };
}

/// A clock the test moves by hand: the header's wall time, a call's duration and the engine's
/// deadline all read it, so they are exact numbers instead of something a test must parse loosely.
const TestClock = struct {
    clock: engine_mod.Clock = .{ .vt = &engine_mod.Clock.Bind(@This(), nowMs).vt },
    now: i64 = 1000,

    fn nowMs(self: *@This()) i64 {
        return self.now;
    }
};

/// `onUpdate` (`execute.js:445-447`): every published `details` snapshot, in order.
const Updates = struct {
    update: codemode_run.Update = .{ .vt = &codemode_run.Update.Bind(@This(), publish).vt },
    alloc: std.mem.Allocator,
    seen: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Updates) void {
        for (self.seen.items) |json| self.alloc.free(json);
        self.seen.deinit(self.alloc);
    }

    fn publish(self: *@This(), details_json: []const u8) anyerror!void {
        try self.seen.append(self.alloc, try self.alloc.dupe(u8, details_json));
    }
};

/// `options.appendEntry` (`execute.js:546-550`): the `codemode-store` entries a run asked for.
const Entries = struct {
    append_entry: codemode_run.AppendEntry = .{ .vt = &codemode_run.AppendEntry.Bind(@This(), append).vt },
    alloc: std.mem.Allocator,
    types: std.ArrayList([]u8) = .empty,
    data: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Entries) void {
        for (self.types.items) |text| self.alloc.free(text);
        for (self.data.items) |text| self.alloc.free(text);
        self.types.deinit(self.alloc);
        self.data.deinit(self.alloc);
    }

    fn append(self: *@This(), entry_type: []const u8, data_json: []const u8) anyerror!void {
        try self.types.append(self.alloc, try self.alloc.dupe(u8, entry_type));
        try self.data.append(self.alloc, try self.alloc.dupe(u8, data_json));
    }
};

/// Where an output file "goes": a stable path, so the `[Full output: …]` trailer and the image label
/// are assertable. `CM7 tool: the output writer writes the run into the temp directory` uses the
/// real writer instead.
const Files = struct {
    files: render.OutputFiles = .{ .ctx = null, .write = write },
    path: []const u8 = "cm7-output.txt",
    writes: usize = 0,

    fn init(self: *Files, path: []const u8) void {
        self.* = .{ .path = path };
        self.files.ctx = self;
    }

    fn write(ctx: ?*anyopaque, a: std.mem.Allocator, extension: []const u8, data: []const u8) std.mem.Allocator.Error!render.Saved {
        _ = extension;
        _ = data;
        const self: *Files = @ptrCast(@alignCast(ctx.?));
        self.writes += 1;
        return .{ .path = try a.dupe(u8, self.path) };
    }
};

/// One test's world: the real Pi registry plus the fixtures, and the catalogue the prelude's tool
/// table is rendered from.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    runtime: *builtin_tools.Runtime,
    reg: tools.Registry,
    catalogue: catalogue_mod.Catalogue,

    /// Built in place: the runtime and the catalogue keep entry pointers into `self`, so a `Fixture`
    /// returned by value would leave them pointing at a dead frame.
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
    }

    fn deinit(self: *Fixture) void {
        self.catalogue.deinit();
        self.runtime.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// A tool that reports a failure in its fields and keeps running until the script's cancel reaches
/// it. pz's tools block the loop thread (decision D-5a), so this is the only way to prove a cancel
/// gets through to a tool that is already running — and to a call record that must read `cancelled`.
const Slow = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    alloc: std.mem.Allocator,
    entered: bool = false,
    saw_cancel: bool = false,
    polls: u32 = 0,

    fn entry(self: *Slow) tools.Entry {
        return .{
            .name = "mcp__s__slow",
            .kind = .mcp,
            .spec = .{
                .kind = .mcp,
                .desc = "A tool that blocks until the script is cancelled",
                .params = &.{},
                .schema_json = "{\"type\":\"object\"}",
                .out = .{ .max_bytes = 64 * 1024, .stream = false },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &self.dispatch,
        };
    }

    fn run(self: *@This(), call: tools.Call, _: *tools.Sink) anyerror!tools.Result {
        self.entered = true;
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
        const text = try a.dupe(u8, "stopped");
        var result = try tools.shared.buildResult(a, call.id, call.at_ms, text, std.math.maxInt(usize), text.len);
        result.final = .{ .failed = .{ .kind = .exec, .msg = "" } };
        result.is_error = true;
        return result;
    }
};

/// One cancel predicate seen through both vtables: the engine's `Cancel` (its interrupt handler) and
/// `tools.CancelSrc` (what a tool polls). A script's cancel is one flag; pz adapts it twice.
const ScriptCancel = struct {
    cancel: engine_mod.Cancel = .{ .vt = &engine_mod.Cancel.Bind(@This(), canceled).vt },
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
    slow: *Slow,
    polls: u32 = 0,

    fn canceled(self: *@This()) bool {
        // Only once a nested call is running, so the script's own evaluation is never interrupted.
        if (!self.slow.entered) return false;
        self.polls += 1;
        return self.polls > 2;
    }
};

/// A registry row for the executor: pz has no `tools.Kind.codemode` until CM-8 adds one, so the F5
/// test registers the executor under `.bash` (whose `{cmd}` argument parses trivially) and hands it
/// the script itself. What that test measures is the loop's `is_err` mapping, not the argument
/// carrier — `CM7 tool: the entry reads the code from the Pi arguments` covers the real `Handler`.
const CodemodeRow = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    base: codemode_run.Options = undefined,
    code: []const u8 = "",

    fn entry(self: *CodemodeRow) tools.Entry {
        return .{
            .name = codemode_run.tool_name,
            .kind = .bash,
            .spec = .{
                .kind = .bash,
                .desc = "Run JavaScript that calls other tools",
                .params = &.{},
                .schema_json = "{\"type\":\"object\",\"required\":[\"code\"],\"properties\":{\"code\":{\"type\":\"string\"}}}",
                .out = .{ .max_bytes = 64 * 1024, .stream = false },
                .timeout_ms = 0,
                .destructive = false,
            },
            .dispatch = &self.dispatch,
        };
    }

    fn run(self: *@This(), call: tools.Call, sink: *tools.Sink) anyerror!tools.Result {
        _ = sink;
        var run_opts = self.base;
        run_opts.call_id = call.id;
        run_opts.at_ms = call.at_ms;
        run_opts.cancel = call.cancel;
        run_opts.code = self.code;
        run_opts.nested = if (call.context) |ctx|
            (if (ctx.nested) |nested| @constCast(nested) else null)
        else
            null;
        return codemode_run.run(run_opts);
    }
};

/// The text a `tools.Result` shows the model: pz concatenates the chunks with nothing between them,
/// which is how Pi's `[header, ...output]` content array reads (`execute.js:574`).
fn outText(a: std.mem.Allocator, out: []const tools.Output) ![]u8 {
    var total: usize = 0;
    for (out) |chunk| total += chunk.chunk.len;
    const text = try a.alloc(u8, total);
    var at: usize = 0;
    for (out) |chunk| {
        @memcpy(text[at..][0..chunk.chunk.len], chunk.chunk);
        at += chunk.chunk.len;
    }
    return text;
}

test "CM7 tool: a script runs and returns Pi's result text" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    var clock = TestClock{};
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-1",
        .at_ms = 7,
        .code = "text(\"hi\");",
        .catalogue = &fixture.catalogue,
        .nested = &nested.nested,
        .clock = &clock.clock,
    });
    defer tools.shared.deinitResult(a, result);

    try testing.expect(!result.is_error);
    try testing.expectEqual(tools.Result.Tag.ok, std.meta.activeTag(result.final));
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expectEqualStrings("Script completed\nWall time 0.0 seconds\nOutput:\nhi", text);
    try testing.expectEqualStrings("{\"calls\":[]}", result.details_json.?);
}

test "CM7 tool: the entry reads the code from the Pi arguments" {
    // The registry row CM-8 publishes points at `codemode_run.Handler`; this is that row's behaviour
    // with a Pi-profile `tools.Call`, whose validated `{code}` object is `Call.pi_args`.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    var clock = TestClock{};
    var handler = codemode_run.Handler{ .base = .{
        .alloc = a,
        .catalogue = &fixture.catalogue,
        .clock = &clock.clock,
    } };
    // `std.json.parseFromSlice` on the arena: `pi_args` must stay alive through the dispatch.
    const pi_args = (try std.json.parseFromSlice(std.json.Value, aa, "{\"code\":\"return 6 * 7;\"}", .{})).value;
    var sink: NullSink = .{};
    const call: tools.Call = .{
        .id = "handler-1",
        .kind = .todo_read,
        .args = .{ .todo_read = .{} },
        .src = .model,
        .at_ms = 3,
        .pi_args = pi_args,
        .context = .{ .cwd = cwd, .session_id = "cm7-session", .nested = &nested.nested },
    };
    const result = try handler.runCall(call, &sink.sink);
    defer tools.shared.deinitResult(a, result);
    try testing.expect(!result.is_error);
    const text = try outText(a, result.out);
    defer a.free(text);
    // The returned value is appended like `text()` (`execute.js:551-552`).
    try testing.expectEqualStrings("Script completed\nWall time 0.0 seconds\nOutput:\n42", text);
}

test "CM7 tool: a failed script is is_err for the model and keeps its output" {
    // Finding F5, measured through the loop: a script that throws is a *result* that carries its
    // output and `isError: true`, so `runTool` must report `is_err` while `output` stays what Pi
    // rendered. Before the mapping change the loop only looked at `Result.final`, which a failed
    // script cannot use (it would throw the output away), so `is_err` was false here.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var row = CodemodeRow{ .code = "text(\"before\");\nthrow new Error(\"boom\");" };
    const entries = [_]tools.Entry{row.entry()};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};
    row.base = .{ .alloc = a, .catalogue = &fixture.catalogue };

    const result = try loop.runTool(opts(aa, fixture.reg, &mode, cwd), .{
        .id = "codemode-1",
        .name = codemode_run.tool_name,
        .args = "{\"cmd\":\"unused\"}",
    });
    defer result.deinit(aa);

    try testing.expect(result.is_err);
    try testing.expect(std.mem.startsWith(u8, result.output, "Script failed\nWall time "));
    try testing.expect(std.mem.indexOf(u8, result.output, "before") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "Script error:") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "Error: boom") != null);
    // `details.calls` reaches the caller even for a failed run.
    const details = result.details_json orelse return error.MissingDetails;
    try testing.expect(std.mem.startsWith(u8, details, "{\"calls\":["));
}

test "CM7 tool: the options line is parsed and refused when wrong" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var clock = TestClock{};
    var files = Files{};
    files.init("cm7-options.txt");

    // A good line: `max_output_tokens` reaches the renderer, which truncates to 8 * 4 characters.
    const code = "// @options: {\"max_output_tokens\": 8, \"timeout_ms\": 60000}\ntext(\"abcdefghijklmnopqrstuvwxyz0123456789\");";
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-options",
        .at_ms = 1,
        .code = code,
        .catalogue = &fixture.catalogue,
        .files = files.files,
        .clock = &clock.clock,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(!result.is_error);
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Warning: truncated output") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[Full output: cm7-options.txt (read with offset/limit)]") != null);

    // Pi refuses a bad line before the sandbox exists: its message is the whole text, and there is
    // no header because no script ran.
    const cases = [_]struct { code: []const u8, want: []const u8, runs: bool = false }{
        .{ .code = "const x = 1;\n// @options: {\"timeout_ms\": 5}\nreturn x;", .want = "The // @options: line must be the first line of the input; found one on line 2" },
        .{ .code = "// @options: {\"tokens\": 5}\nreturn 1;", .want = "@options only supports `max_output_tokens` and `timeout_ms`; got `tokens`" },
        .{ .code = "// @options: {\"timeout_ms\": 0}\nreturn 1;", .want = "@options field `timeout_ms` must be a positive integer up to 2147483647" },
        .{ .code = "// @options: {\"max_output_tokens\": -1}\nreturn 1;", .want = "@options field `max_output_tokens` must be a non-negative safe integer" },
        .{ .code = "// @options:\nreturn 1;", .want = "@options must be a JSON object with supported fields `max_output_tokens` and `timeout_ms`" },
        .{ .code = "// @options: []\nreturn 1;", .want = "@options must be a JSON object with supported fields `max_output_tokens` and `timeout_ms`" },
        .{ .code = "// @options: {\"timeout_ms\": 5}", .want = "The @options line must be followed by JavaScript source on subsequent lines" },
        .{ .code = "// @options: {}\nreturn 1;", .want = "Script completed\nWall time 0.0 seconds\nOutput:\n1", .runs = true },
    };
    for (cases) |case| {
        const one = try codemode_run.run(.{
            .alloc = a,
            .call_id = "call-options",
            .at_ms = 1,
            .code = case.code,
            .catalogue = &fixture.catalogue,
            .files = files.files,
            .clock = &clock.clock,
        });
        defer tools.shared.deinitResult(a, one);
        const got = try outText(a, one.out);
        defer a.free(got);
        try testing.expect(std.mem.indexOf(u8, got, case.want) != null);
        if (case.runs) {
            try testing.expect(!one.is_error);
        } else {
            try testing.expect(one.is_error);
            try testing.expectEqualStrings(case.want, got);
        }
    }
}

test "CM7 tool: empty code fails with Pi's message" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-empty",
        .at_ms = 1,
        .code = "  \n\t ",
        .catalogue = &fixture.catalogue,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(result.is_error);
    try testing.expectEqual(tools.Result.Tag.failed, std.meta.activeTag(result.final));
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expectEqualStrings(
        "Expected JavaScript source text (non-empty). Provide JS only, optionally with a first line `// @options: {\"max_output_tokens\": 1000}`.",
        text,
    );
}

test "CM7 tool: each nested call shows up in details.calls while it runs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "note.txt", "alpha\n");

    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var mode: Mode = .{};
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    var updates = Updates{ .alloc = a };
    defer updates.deinit();
    var clock = TestClock{};

    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-calls",
        .at_ms = 3,
        .code = "const one = await tools.read({ path: \"note.txt\" });\nreturn one;",
        .catalogue = &fixture.catalogue,
        .nested = &nested.nested,
        .on_update = &updates.update,
        .clock = &clock.clock,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(!result.is_error);

    // Pi publishes once before the VM starts, once when the call starts (`status:"running"`) and
    // once when it settles (`status:"ok"` with its duration).
    try testing.expect(updates.seen.items.len >= 3);
    try testing.expectEqualStrings("{\"calls\":[]}", updates.seen.items[0]);
    var saw_running = false;
    var saw_ok = false;
    for (updates.seen.items) |json| {
        if (std.mem.indexOf(u8, json, "\"name\":\"read\"") == null) continue;
        if (std.mem.indexOf(u8, json, "\"status\":\"running\"") != null) saw_running = true;
        if (std.mem.indexOf(u8, json, "\"status\":\"ok\"") != null and std.mem.indexOf(u8, json, "\"durationMs\":") != null) saw_ok = true;
    }
    try testing.expect(saw_running);
    try testing.expect(saw_ok);
    const details = result.details_json.?;
    try testing.expect(std.mem.indexOf(u8, details, "\"id\":\"call-calls/?\"") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"name\":\"read\"") != null);
    try testing.expect(std.mem.indexOf(u8, details, "note.txt") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"status\":\"ok\"") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"durationMs\":") != null);
}

test "CM7 tool: a cancelled call aborts the script and records the call cancelled" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    const cwd = try iog.realpathAlloc(aa, tmp.dir, ".");

    var slow = Slow{ .alloc = aa };
    const entries = [_]tools.Entry{slow.entry()};
    var fixture: Fixture = undefined;
    try fixture.init(a, &entries);
    defer fixture.deinit();
    var mode: Mode = .{};
    var nested = loop.NestedTools.init(opts(aa, fixture.reg, &mode, cwd));
    var cancel = ScriptCancel{ .slow = &slow };
    var clock = TestClock{};

    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-cancel",
        .at_ms = 5,
        .code = "await tools.mcp__s__slow({});\nreturn 1;",
        .catalogue = &fixture.catalogue,
        .nested = &nested.nested,
        .cancel = &cancel.cancel_src,
        .clock = &clock.clock,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(slow.saw_cancel);
    try testing.expect(result.is_error);
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Script failed") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Script aborted: Execution aborted") != null);
    try testing.expect(std.mem.indexOf(u8, text, "mcp__s__slow (cancelled)") != null);
    // The record's own status is `cancelled`: Pi sets it when the call's signal aborted.
    const details = result.details_json.?;
    try testing.expect(std.mem.indexOf(u8, details, "\"name\":\"mcp__s__slow\"") != null);
    try testing.expect(std.mem.indexOf(u8, details, "\"status\":\"cancelled\"") != null);
}

test "CM7 tool: the store's writes are appended only on success" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();

    // A previous run's entry is replayed into `load()`.
    const branch = [_]store_mod.Entry{
        .{ .custom_type = store_mod.CODEMODE_STORE_ENTRY_TYPE, .data_json = "{\"set\":{\"kept\":\"\\\"from-a-previous-run\\\"\"},\"delete\":[]}" },
    };
    var entries = Entries{ .alloc = a };
    defer entries.deinit();
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-store",
        .at_ms = 9,
        .code = "const seen = load(\"kept\");\nstore(\"answer\", 42);\nreturn seen;",
        .catalogue = &fixture.catalogue,
        .store_entries = &branch,
        .append_entry = &entries.append_entry,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(!result.is_error);
    try testing.expectEqual(@as(usize, 1), entries.types.items.len);
    try testing.expectEqualStrings(store_mod.CODEMODE_STORE_ENTRY_TYPE, entries.types.items[0]);
    try testing.expectEqualStrings("{\"set\":{\"answer\":42},\"delete\":[]}", entries.data.items[0]);
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "from-a-previous-run") != null);

    // A failed run appends nothing, even when it stored something first.
    var failed_entries = Entries{ .alloc = a };
    defer failed_entries.deinit();
    const failed = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-store",
        .at_ms = 9,
        .code = "store(\"lost\", 1);\nthrow new Error(\"nope\");",
        .catalogue = &fixture.catalogue,
        .append_entry = &failed_entries.append_entry,
    });
    defer tools.shared.deinitResult(a, failed);
    try testing.expect(failed.is_error);
    try testing.expectEqual(@as(usize, 0), failed_entries.types.items.len);
}

test "CM7 tool: the result respects the tool's out budget" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    var files = Files{};
    files.init("cm7-budget.txt");

    // 4000 characters of output: Pi's own 10 000-token budget does not truncate it, pz's byte
    // budget does, and the result is pz's usual truncated chunk plus the `trunc` meta chunk.
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-budget",
        .at_ms = 1,
        .code = "text(\"x\".repeat(4000));",
        .catalogue = &fixture.catalogue,
        .files = files.files,
        .max_bytes = 512,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(result.out.len == 2);
    try testing.expect(result.out[0].truncated);
    try testing.expectEqual(@as(usize, 512), result.out[0].chunk.len);
    try testing.expectEqual(tools.Output.Stream.meta, result.out[1].stream);
    try testing.expect(std.mem.indexOf(u8, result.out[1].chunk, "\"full_bytes\":") != null);
    try testing.expect(std.mem.indexOf(u8, result.details_json.?, "\"fullOutputPath\":") == null);

    // Pi truncates first: with a small token budget its `[Full output: …]` trailer is what the byte
    // budget then keeps, and the spilled path reaches `details.fullOutputPath`.
    const budgeted = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-budget",
        .at_ms = 1,
        .code = "// @options: {\"max_output_tokens\": 40}\ntext(\"y\".repeat(4000));",
        .catalogue = &fixture.catalogue,
        .files = files.files,
        .max_bytes = 4096,
    });
    defer tools.shared.deinitResult(a, budgeted);
    const text = try outText(a, budgeted.out);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Warning: truncated output") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[Full output: cm7-budget.txt (read with offset/limit)]") != null);
    try testing.expect(text.len <= 4096);
    try testing.expect(std.mem.indexOf(u8, budgeted.details_json.?, "\"fullOutputPath\":\"cm7-budget.txt\"") != null);
}

test "CM7 tool: the output writer writes the run into the temp directory" {
    // The real `writeOutputFile`: Pi puts the full text and each image in the OS temp directory
    // (`utils/output-files.js:15-24`), and the model reaches them through the text.
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-spill",
        .at_ms = 1,
        .code = "// @options: {\"max_output_tokens\": 4}\ntext(\"z\".repeat(400));",
        .catalogue = &fixture.catalogue,
    });
    defer tools.shared.deinitResult(a, result);
    const details = result.details_json.?;
    const key = "\"fullOutputPath\":\"";
    const start = std.mem.indexOf(u8, details, key) orelse return error.MissingFullOutputPath;
    const rest = details[start + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return error.MissingFullOutputPath;
    const path = rest[0..end];
    defer iog.deleteFileAbsolute(path) catch {};
    try testing.expect(std.mem.indexOf(u8, path, codemode_run.OUTPUT_FILE_PREFIX ++ "-") != null);
    try testing.expect(std.mem.endsWith(u8, path, ".txt"));
    var file = try iog.openFileAbsolute(path, .{});
    defer file.close(iog.get());
    const spilled = try iog.readFileAllocHandle(a, file, 1 << 20);
    defer a.free(spilled);
    try testing.expect(std.mem.startsWith(u8, spilled, "zzzz"));
}

test "CM7 tool: an engine failure is a sandbox error, not a panic" {
    const a = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{});
    defer fixture.deinit();

    // A prelude that hands the host a payload it cannot serve: a `done` report of a megabyte of `{`
    // with an embedded NUL. Hard rule 5: the run reports a `sandbox` failure with Pi's text and
    // keeps what it produced; it never panics and never indexes into a slice.
    const broken =
        \\(function (bridge) {
        \\  return {
        \\    settle: function () {},
        \\    run: function () {
        \\      bridge('output', 'text', 'kept');
        \\      bridge('done', 'true', '{"value":' + new Array(1024 * 1024 + 1).join('{') + '\u0000');
        \\    },
        \\    stalled: function () { return false; }
        \\  };
        \\})
    ;
    const result = try codemode_run.run(.{
        .alloc = a,
        .call_id = "call-broken",
        .at_ms = 1,
        .code = "return 1;",
        .catalogue = &fixture.catalogue,
        .prelude_source = broken,
    });
    defer tools.shared.deinitResult(a, result);
    try testing.expect(result.is_error);
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Script failed") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Script sandbox failed: Sandbox bridge broken: ") != null);
    // What the script had already produced is still there.
    try testing.expect(std.mem.indexOf(u8, text, "kept") != null);
}
