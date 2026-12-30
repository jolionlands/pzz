//! The `workflow` tool: a JavaScript script that hands parts of a task to agents
//! and combines their answers. The scripts are the ones of the
//! `pi-dynamic-workflows` package (`export const meta`, `agent()`, `parallel()`,
//! `pipeline()`, `phase()`); the engine is pz's codemode sandbox and the agents
//! are the ones of the `subagent` tool.
//!
//! A flow runs on one thread: the tool call's own, or one of its own with
//! `background`. That thread owns the script engine. The screen reads a flow
//! under `mu`; the agents of a flow live in the run's job list like any other,
//! marked with their flow so that `bg_wait` leaves them to it.
//!
//! What pz cannot do, it says: `isolation`, `thread`, `cwd` and `checkpoint()`
//! are refused in the script with what to do in their place.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("tools/plugin.zig");
const tools = @import("tools.zig");
const subagents = @import("subagents.zig");
const agent_stat = @import("agent_stat.zig");
const short_text = @import("short_text.zig");
const engine_mod = @import("codemode/engine.zig");
const types = @import("codemode/types.zig");
const store = @import("workflow_store.zig");
const hub_tool = @import("tools/hub_tool.zig");
const pi_errors = @import("pi_errors.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Engine = engine_mod.Engine;
const Dir = std.Io.Dir;

pub const tool_name = "workflow";

const max_script_bytes = store.max_script_bytes;
const max_result_bytes = 48 * 1024;
const max_phases = 24;
const max_log_lines = 40;
/// How deep a value of a script or of a call may nest. The JSON writer of a
/// safe build stops the process at 256.
const max_depth = 100;
/// How often a script may ask for an agent that is refused before it is ended:
/// one that catches the error in a loop would go on for ever.
const max_refusals = 64;
const default_concurrency = 4;
const max_concurrency = 16;
const default_max_agents = 200;
const poll_ns = 15 * std.time.ns_per_ms;

pub const FlowState = enum(u8) {
    running,
    done,
    failed,
    stopped,

    pub fn live(self: FlowState) bool {
        return self == .running;
    }
};

pub const Phase = short_text.Short(60);

/// One agent of a flow. The job lives until the run ends.
pub const Member = struct { job: *subagents.Job, phase: u8 };
pub const no_phase = std.math.maxInt(u8);

pub const Flow = struct {
    id: short_text.Short(24) = .{},
    call_id: []u8 = &.{},
    background: bool = false,
    /// `bg_wait` handed the result over: a wait for all does not repeat it.
    collected: std.atomic.Value(bool) = .init(false),
    started_ms: i64 = 0,
    /// Read after the state is acquired as ended, like the result.
    ended_ms: i64 = 0,
    state: std.atomic.Value(u8) = .init(@backingInt(FlowState.running)),
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// The run's own text of how it ended, owned by the run's allocator.
    result: []u8 = &.{},
    thread: ?std.Thread = null,

    /// Guards everything below: the flow's thread writes, the screen reads.
    mu: std.Io.Mutex = .init,
    name: short_text.Short(64) = .{},
    description: short_text.Short(160) = .{},
    phases: [max_phases]Phase = @splat(.{}),
    phase_count: u8 = 0,
    phase: u8 = no_phase,
    members: std.ArrayListUnmanaged(Member) = .empty,
    /// Calls that wait for a free place.
    queued: u32 = 0,
    log: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn getState(self: *const Flow) FlowState {
        return @fromBackingInt(@intCast(self.state.load(.acquire)));
    }

    pub fn hold(self: *Flow) void {
        self.mu.lockUncancelable(iog.get());
    }

    pub fn release(self: *Flow) void {
        self.mu.unlock(iog.get());
    }

    pub fn deinit(self: *Flow, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.result);
        self.members.deinit(alloc);
        for (self.log.items) |line| alloc.free(line);
        self.log.deinit(alloc);
    }

    /// A number that changes when the chat row has something new to show: a
    /// phase, an agent that started or one that ended. Not a clock.
    pub fn step(self: *Flow) u32 {
        self.hold();
        defer self.release();
        var over: u32 = 0;
        for (self.members.items) |member| over += @intFromBool(member.job.getState().terminal());
        return (@as(u32, self.phase) << 24) ^ (@as(u32, @intCast(self.members.items.len & 0xFFF)) << 12) ^ (over & 0xFFF) ^ (@as(u32, @intFromBool(self.name.len != 0)) << 31);
    }

    pub fn nameNow(self: *Flow) short_text.Short(64) {
        self.hold();
        defer self.release();
        return self.name;
    }

    fn enterPhase(self: *Flow, title: []const u8) void {
        self.hold();
        defer self.release();
        self.phase = self.phaseIndex(title);
    }

    /// The phase with this title, added when the script did not declare it.
    /// The caller holds the lock.
    fn phaseIndex(self: *Flow, title: []const u8) u8 {
        const wanted = Phase.from(title);
        if (wanted.len == 0) return no_phase;
        for (self.phases[0..self.phase_count], 0..) |*known, i| {
            if (std.mem.eql(u8, known.text(), wanted.text())) return @intCast(i);
        }
        if (self.phase_count == max_phases) return no_phase;
        self.phases[self.phase_count] = wanted;
        self.phase_count += 1;
        return self.phase_count - 1;
    }

    fn addLog(self: *Flow, alloc: Allocator, text: []const u8) Allocator.Error!void {
        var end = @min(text.len, 600);
        while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
        const line = try alloc.dupe(u8, text[0..end]);
        errdefer alloc.free(line);
        self.hold();
        defer self.release();
        if (self.log.items.len == max_log_lines) alloc.free(self.log.orderedRemove(0));
        try self.log.append(alloc, line);
    }
};

// ---------------------------------------------------------------------------
// What the UI reads
// ---------------------------------------------------------------------------

/// The `workflow` field of a result's details.
pub const Record = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    state: FlowState = .running,
    background: bool = false,
    phases: []const []const u8 = &.{},
    /// Index into `phases`; null before the first one.
    phase: ?u8 = null,
    agents: []const Agent = &.{},
    queued: u32 = 0,
    ms: u64 = 0,

    pub const Agent = struct { phase: ?u8 = null, stat: agent_stat.Stat };
};

pub const Details = struct {
    workflow: Record,
    /// See `agent_stat.Details.results`.
    results: []const bool = &.{},
};

/// A copy of the flow for one draw or one record, in `a`.
pub fn record(a: Allocator, flow: *Flow, now_ms: i64) Allocator.Error!Record {
    const state = flow.getState();
    flow.hold();
    defer flow.release();
    const phases = try a.alloc([]const u8, flow.phase_count);
    for (phases, flow.phases[0..flow.phase_count]) |*to, *from| to.* = try a.dupe(u8, from.text());
    const agents = try a.alloc(Record.Agent, flow.members.items.len);
    for (agents, flow.members.items) |*to, member| {
        const live = try a.create(subagents.Live);
        to.* = .{ .phase = if (member.phase == no_phase) null else member.phase, .stat = agent_stat.of(member.job, live, now_ms) };
    }
    return .{
        .id = try a.dupe(u8, flow.id.text()),
        .name = try a.dupe(u8, flow.name.text()),
        .description = try a.dupe(u8, flow.description.text()),
        .state = state,
        .background = flow.background,
        .phases = phases,
        .phase = if (flow.phase == no_phase) null else flow.phase,
        .agents = agents,
        .queued = flow.queued,
        .ms = @intCast(@max(0, (if (state.live()) now_ms else flow.ended_ms) - flow.started_ms)),
    };
}

/// The details JSON of a `workflow` result, owned by `alloc`.
pub fn json(alloc: Allocator, flow: *Flow) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var made = try record(a, flow, iog.unixMilli());
    const agents = try a.dupe(Record.Agent, made.agents);
    for (agents) |*one| {
        one.stat.tool = "";
        one.stat.detail = "";
    }
    made.agents = agents;
    return std.json.Stringify.valueAlloc(alloc, Details{ .workflow = made }, .{});
}

// ---------------------------------------------------------------------------
// The script
// ---------------------------------------------------------------------------

const Meta = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    phases: []const []const u8 = &.{},
};

/// The script as the engine runs it: no fence, and `export const meta` as a
/// plain constant that reports itself once it is evaluated.
const Source = union(enum) { code: Prepared, wrong: []const u8 };
const Prepared = struct { text: []const u8, has_meta: bool = false };

fn prepare(a: Allocator, raw: []const u8) Allocator.Error!Source {
    var text = std.mem.trim(u8, raw, " \t\r\n\u{feff}");
    if (std.mem.startsWith(u8, text, "```")) {
        const first = std.mem.indexOfScalar(u8, text, '\n') orelse return .{ .wrong = "the script is empty" };
        const last = std.mem.lastIndexOf(u8, text, "```").?;
        text = std.mem.trim(u8, text[first + 1 .. @max(first + 1, last)], " \t\r\n");
    }
    if (text.len == 0) return .{ .wrong = "the script is empty" };
    if (text.len > max_script_bytes) return .{ .wrong = "the script is longer than 256 KB" };
    const word = "export const meta";
    const at = lineStart(text, word) orelse return .{ .code = .{ .text = text } };
    const rest = text[at + word.len ..];
    const open = std.mem.indexOfScalar(u8, rest, '{') orelse return .{ .wrong = meta_text };
    if (!std.mem.eql(u8, std.mem.trim(u8, rest[0..open], " \t\r\n"), "=")) return .{ .wrong = meta_text };
    const close = objectEnd(rest[open..]) orelse return .{ .wrong = meta_text };
    const end = open + close;
    return .{ .code = .{
        .text = try std.fmt.allocPrint(a, "{s}const meta{s};__wf_meta(meta);{s}", .{ text[0..at], rest[0..end], rest[end..] }),
        .has_meta = true,
    } };
}

const export_text = "the only export is `export const meta = { name, description, phases }`; write the rest as plain statements and end with `return`";
const meta_text = "the script starts with `export const meta = { name: '...', description: '...' }`";

/// Where a line of `text` starts with `word`.
fn lineStart(text: []const u8, word: []const u8) ?usize {
    var at: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| : (at += line.len + 1) {
        const said = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, said, word)) return at + (line.len - said.len);
    }
    return null;
}

/// The end (exclusive) of the object literal `text` starts with: braces inside
/// strings and comments do not count.
fn objectEnd(text: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            '"', '\'', '`' => |quote| {
                i += 1;
                while (i < text.len and text[i] != quote) : (i += 1) {
                    if (text[i] == '\\') i += 1;
                }
            },
            '/' => if (i + 1 < text.len and text[i + 1] == '/') {
                i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return null;
            } else if (i + 1 < text.len and text[i + 1] == '*') {
                i = (std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return null) + 1;
            },
            else => {},
        }
    }
    return null;
}

const library = @embedFile("workflow_lib.js");
const cfg_token = "__CFG__";

const Config = struct {
    agentRetries: u32 = 1,
    agentTimeoutMs: i64 = subagents.default_run_timeout_ms,
    tokenBudget: ?u64 = null,
    args: Value = .null,
    cwd: []const u8 = "",
};

/// The library with its settings, then the script. `lines` is how many lines
/// stand in front of the script, so that an error can name the script's own.
fn assemble(a: Allocator, cfg: Config, script: []const u8) Allocator.Error!struct { code: []const u8, lines: usize } {
    const plain = try std.json.Stringify.valueAlloc(a, cfg, .{});
    const literal = try std.json.Stringify.valueAlloc(a, plain, .{});
    const lib = try std.mem.replaceOwned(u8, a, library, cfg_token, literal);
    return .{ .code = try std.mem.concat(a, u8, &.{ lib, "\n", script }), .lines = std.mem.count(u8, lib, "\n") + 1 };
}

pub const listSaved = store.list;

fn unknownSaved(a: Allocator, dirs: subagents.AgentDirs, name: []const u8) ![]const u8 {
    const known = try store.list(a, dirs);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(a, "No saved workflow is named \"{s}\". ", .{name});
    if (known.len == 0) {
        try out.appendSlice(a, "None is saved yet: pass `script`, and `save: true` to keep it.");
    } else {
        try out.appendSlice(a, "Saved: ");
        for (known, 0..) |one, i| try out.print(a, "{s}{s}", .{ if (i == 0) "" else ", ", one.name });
        try out.append(a, '.');
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// JSON from a script or a model
// ---------------------------------------------------------------------------

fn parse(comptime T: type, a: Allocator, text: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, a, try types.repairedJson(a, text) orelse text, .{ .ignore_unknown_fields = true });
}

fn tooDeep(value: Value, left: usize) bool {
    switch (value) {
        .array => |list| {
            if (left == 0) return true;
            for (list.items) |item| if (tooDeep(item, left - 1)) return true;
        },
        .object => |map| {
            if (left == 0) return true;
            for (map.values()) |item| if (tooDeep(item, left - 1)) return true;
        },
        else => {},
    }
    return false;
}

/// How deep the lists and objects of a JSON text nest.
fn depthOf(text: []const u8) usize {
    var depth: usize = 0;
    var most: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => quoted = !quoted,
        '\\' => i += 1,
        '[', '{' => if (!quoted) {
            depth += 1;
            most = @max(most, depth);
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return most;
}

// ---------------------------------------------------------------------------
// Running
// ---------------------------------------------------------------------------

/// The call's arguments, resolved. Everything lives in the request's arena.
const Request = struct {
    arena: std.heap.ArenaAllocator,
    dirs: subagents.AgentDirs,
    script: []const u8,
    /// The script as it was given, for `save`.
    source: []const u8,
    save: bool = false,
    cfg: Config,
    tiers: store.Tiers,
    exclude: []const u8,
    concurrency: usize,
    max_agents: usize,
};

const stopped_text = "The workflow was stopped before it finished.";

const Slot = struct {
    call: f64,
    job: *subagents.Job,
    /// The tier that chose the model, in the run's arena. Empty for none.
    tier: []const u8 = "",
};

const Runner = struct {
    run: *subagents.Run,
    flow: *Flow,
    req: *Request,
    outer: ?*tools.CancelSrc,
    cancel: engine_mod.Cancel = .{ .vt = &engine_mod.Cancel.Bind(@This(), isCanceled).vt },
    slots: std.ArrayListUnmanaged(Slot) = .empty,
    /// The agent calls that already have a slot.
    begun: std.AutoHashMapUnmanaged(u64, void) = .empty,
    started: usize = 0,
    refused: usize = 0,
    /// The text of `error.KeptAsking`.
    why: []const u8 = "",
    meta: Meta = .{},
    /// What one pass over the calls needs. A script can run for hours, so
    /// nothing of a pass stays.
    scratch: std.heap.ArenaAllocator,

    fn isCanceled(self: *Runner) bool {
        if (self.flow.stop_requested.load(.acquire)) return true;
        const source = self.outer orelse return false;
        return source.isCanceled();
    }

    const HostCall = types.HostCall;
    const End = struct { state: FlowState, text: []const u8 };

    /// Runs the script to its end. Every agent of the flow is over then.
    fn go(self: *Runner) !End {
        const a = self.req.arena.allocator();
        defer self.stopAgents();
        const ready = try assemble(a, self.req.cfg, self.req.script);
        var engine = try Engine.init(self.run.alloc, .{
            .cancel = &self.cancel,
            .globals_json = "[{\"name\":\"__wf_agent\"},{\"name\":\"__wf_phase\"},{\"name\":\"__wf_log\"},{\"name\":\"__wf_saved\"},{\"name\":\"__wf_meta\"}]",
        });
        defer engine.deinit();
        try engine.start(ready.code);
        while (true) {
            if (engine.drain() != .awaiting_call) {
                // What the script said right before its end still counts.
                for (engine.calls.items) |call| _ = self.note(call) catch |err| return self.ended(err);
                for (engine.outputItems()) |item| switch (item) {
                    .text, .console => |text| try self.flow.addLog(self.run.alloc, text),
                    .image => {},
                };
                break;
            }
            if (self.serve(&engine) catch |err| return self.ended(err)) continue;
            if (self.isCanceled()) return .{ .state = .stopped, .text = stopped_text };
            iog.sleepNs(poll_ns) catch {};
        }
        const report = engine.report();
        if (report.ok) return .{ .state = .done, .text = try resultText(a, report.value_json) };
        const why = report.failure orelse return .{ .state = .failed, .text = "The script ended without a result." };
        if (why.kind == .aborted or self.isCanceled()) return .{ .state = .stopped, .text = stopped_text };
        const text = try ownLines(a, why.stack orelse why.message, ready.lines);
        const module = lineStart(self.req.script, "import ") != null or lineStart(self.req.script, "export ") != null;
        if (module and std.mem.indexOf(u8, text, "SyntaxError") != null) return .{ .state = .failed, .text = try std.fmt.allocPrint(a, "{s}\n{s}.", .{ text, export_text }) };
        return .{ .state = .failed, .text = text };
    }

    /// The run a fault of the script ends, or the error itself.
    fn ended(self: *const Runner, err: anyerror) !End {
        return switch (err) {
            error.KeptAsking => .{ .state = .failed, .text = self.why },
            error.BadName => .{ .state = .failed, .text = "Nothing was saved or run: `save` needs a meta.name without spaces and path characters." },
            else => err,
        };
    }

    /// Answers what can be answered now. True when the script has news.
    fn serve(self: *Runner, engine: *Engine) !bool {
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        var news = false;
        var i: usize = 0;
        while (i < engine.calls.items.len) {
            const call = engine.calls.items[i];
            if (std.mem.eql(u8, call.name, "__wf_agent")) {
                i += 1;
                continue;
            }
            // The answer takes the call out of the list.
            try self.quick(engine, call);
            news = true;
        }
        i = 0;
        while (i < self.slots.items.len) {
            const slot = self.slots.items[i];
            if (!slot.job.getState().terminal()) {
                i += 1;
                continue;
            }
            _ = self.slots.swapRemove(i);
            try self.answer(engine, slot.call, try self.replyOf(slot));
            news = true;
        }
        var waiting: u32 = 0;
        i = 0;
        while (i < engine.calls.items.len) {
            const call = engine.calls.items[i];
            if (self.begun.contains(@bitCast(call.id))) {
                i += 1;
                continue;
            }
            if (self.slots.items.len >= self.req.concurrency or !self.run.hasRoom()) {
                waiting += 1;
                i += 1;
                continue;
            }
            const refusal = self.begin(call) catch |err| switch (err) {
                // Another agent of the session took the last place.
                error.AsyncCapacity => {
                    waiting += 1;
                    i += 1;
                    continue;
                },
                else => return err,
            };
            if (refusal) |reply| {
                self.refused += 1;
                if (self.refused > max_refusals) {
                    self.why = try std.fmt.allocPrint(self.req.arena.allocator(), "The script kept calling agent() after it was refused, so it was ended. The last reason: {s}", .{reply.@"error"});
                    return error.KeptAsking;
                }
                try self.answer(engine, call.id, reply);
                // The script hears of it before the next call is looked at: one
                // mistake in a wide parallel() ends it here.
                return true;
            } else i += 1;
        }
        self.flow.hold();
        self.flow.queued = waiting;
        self.flow.release();
        return news;
    }

    const Reply = struct { ok: bool, text: []const u8 = "", @"error": []const u8 = "", fatal: bool = false, final: bool = false, tokens: u64 = 0 };

    fn answer(self: *Runner, engine: *Engine, id: f64, reply: Reply) !void {
        _ = self.begun.remove(@bitCast(id));
        const text = try std.json.Stringify.valueAlloc(self.run.alloc, reply, .{});
        defer self.run.alloc.free(text);
        engine.settle(id, true, text, null) catch |err| switch (err) {
            // The engine has the failure; the next drain reports it.
            error.JSException => {},
            else => return err,
        };
    }

    /// What the script says about itself: a line for the log, the phase it is
    /// in, its `meta`. False for any other call.
    fn note(self: *Runner, call: HostCall) !bool {
        const a = self.scratch.allocator();
        const given: Value = if (call.args_json) |text| try parse(Value, a, text) else .null;
        if (std.mem.eql(u8, call.name, "__wf_log")) {
            if (given == .string) try self.flow.addLog(self.run.alloc, given.string);
        } else if (std.mem.eql(u8, call.name, "__wf_phase")) {
            if (given == .string) self.flow.enterPhase(given.string);
        } else if (std.mem.eql(u8, call.name, "__wf_meta")) {
            try self.declare(given);
        } else return false;
        return true;
    }

    /// The calls that need no agent.
    fn quick(self: *Runner, engine: *Engine, call: HostCall) !void {
        const a = self.scratch.allocator();
        const given: Value = if (call.args_json) |text| try parse(Value, a, text) else .null;
        if (!try self.note(call) and std.mem.eql(u8, call.name, "__wf_saved")) {
            const name = if (given == .string) given.string else "";
            const Found = struct { ok: bool, script: []const u8 = "", @"error": []const u8 = "" };
            const saved = store.load(a, self.req.dirs, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.settleSaved(engine, call.id, Found{ .ok = false, .@"error" = try std.fmt.allocPrint(a, "The saved workflow \"{s}\" cannot be read ({s})", .{ name, @errorName(err) }) }),
            };
            const found: Found = if (saved) |one| switch (try prepare(a, one.script)) {
                .code => |code| .{ .ok = true, .script = code.text },
                .wrong => |why| .{ .ok = false, .@"error" = try std.fmt.allocPrint(a, "The saved workflow \"{s}\" cannot run: {s}", .{ name, why }) },
            } else .{ .ok = false, .@"error" = try unknownSaved(a, self.req.dirs, name) };
            return self.settleSaved(engine, call.id, found);
        }
        return engine.settle(call.id, true, "null", null);
    }

    fn settleSaved(self: *Runner, engine: *Engine, id: f64, found: anytype) !void {
        return engine.settle(id, true, try std.json.Stringify.valueAlloc(self.scratch.allocator(), found, .{}), null);
    }

    /// The script's `meta`: the names the screen shows, and the name it is
    /// saved under. A nested script reports none.
    fn declare(self: *Runner, given: Value) !void {
        const a = self.req.arena.allocator();
        const name = stringOf(given, "name") orelse "";
        const about = stringOf(given, "description") orelse "";
        if (self.req.save and !store.validName(name)) return error.BadName;
        self.meta = .{ .name = try a.dupe(u8, name), .description = try a.dupe(u8, about) };
        if (given != .object) return;
        self.flow.hold();
        defer self.flow.release();
        if (name.len != 0) self.flow.name.set(name);
        self.flow.description.set(about);
        const listed = given.object.get("phases") orelse return;
        if (listed != .array) return;
        for (listed.array.items) |phase| {
            const title = if (phase == .string) phase.string else stringOf(phase, "title") orelse continue;
            _ = self.flow.phaseIndex(title);
        }
    }

    /// Starts the agent of a call. Returns the answer when it does not start.
    fn begin(self: *Runner, call: HostCall) !?Reply {
        const a = self.scratch.allocator();
        const Asked = struct {
            prompt: []const u8,
            label: []const u8 = "",
            phase: []const u8 = "",
            model: ?[]const u8 = null,
            tier: ?[]const u8 = null,
            agentType: ?[]const u8 = null,
            thinking: ?[]const u8 = null,
            timeoutMs: ?f64 = null,
        };
        const asked = parse(Asked, a, call.args_json orelse "{}") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .ok = false, .fatal = true, .@"error" = "agent(): model, tier, agentType and thinking are names, timeoutMs is a number" },
        };
        if (self.started >= self.req.max_agents)
            return .{ .ok = false, .fatal = true, .@"error" = try std.fmt.allocPrint(a, "The workflow reached its limit of {d} agents", .{self.req.max_agents}) };
        var args = subagents.SubagentArgs{
            .agent = asked.agentType orelse "agent",
            .task = asked.prompt,
            .title = asked.label,
            .model = asked.model,
            .background = true,
            .flow = self.flow,
        };
        if (asked.timeoutMs) |ms| if (ms >= 1 and ms <= @as(f64, @floatFromInt(subagents.max_run_timeout_ms))) {
            args.timeout_ms = @intFromFloat(ms);
        };
        var tier: []const u8 = "";
        if (args.model == null) if (asked.tier) |wanted| {
            // The key of the map lives as long as the request.
            tier = if (self.req.tiers.tiers.map.getEntry(wanted)) |entry| entry.key_ptr.* else "";
            args.model = self.req.tiers.tiers.map.get(wanted) orelse
                return .{ .ok = false, .fatal = true, .@"error" = try std.fmt.allocPrint(a, "agent(): there is no model tier \"{s}\" in workflows/model-tiers.json", .{wanted}) };
        };
        if (asked.agentType != null) {
            if (try subagents.resolveArgs(a, self.req.dirs, &args)) |refusal| return .{ .ok = false, .fatal = true, .@"error" = refusal };
        } else if (args.model == null) if (self.req.tiers.tiers.map.get("medium")) |model| {
            args.model = model;
            tier = "medium";
        };
        if (asked.thinking) |level| args.thinking = level;
        // An agent does its own part: it does not start more of them.
        args.exclude_tools = if (args.exclude_tools) |own| try std.fmt.allocPrint(a, "{s},{s}", .{ own, self.req.exclude }) else self.req.exclude;
        const job = self.run.startMember(args) catch |err| {
            if (err == error.AsyncCapacity and self.run.max_active_async.? != 0) return error.AsyncCapacity;
            const text = try subagents.launchFailureText(a, self.run, err, "did not start", null);
            return .{ .ok = false, .fatal = true, .@"error" = text };
        };
        self.started += 1;
        try self.slots.append(self.run.alloc, .{ .call = call.id, .job = job, .tier = tier });
        try self.begun.put(self.run.alloc, @bitCast(call.id), {});
        self.flow.hold();
        defer self.flow.release();
        const phase = if (asked.phase.len == 0) self.flow.phase else self.flow.phaseIndex(asked.phase);
        try self.flow.members.append(self.run.alloc, .{ .job = job, .phase = phase });
        return null;
    }

    fn replyOf(self: *Runner, slot: Slot) !Reply {
        const a = self.scratch.allocator();
        const job = slot.job;
        const used = job.usageSnapshot();
        const tokens = used.input +| used.output +| used.cache_read +| used.cache_write;
        switch (job.getState()) {
            .done => return .{ .ok = true, .text = job.result orelse "", .tokens = tokens },
            // An agent the person stopped is not started again.
            .canceled => return .{ .ok = false, .@"error" = "it was stopped", .final = true, .fatal = self.isCanceled(), .tokens = tokens },
            else => {},
        }
        if (job.timed_out) return .{ .ok = false, .@"error" = "it ran out of time", .tokens = tokens };
        const raw = job.err_msg orelse "it failed";
        if (!pi_errors.refusesRequest(raw)) return .{ .ok = false, .@"error" = try a.dupe(u8, raw), .tokens = tokens };
        // The same request is refused again, so the script gets to know now.
        const model = job.model orelse "the model";
        const chosen = if (slot.tier.len == 0) "" else try std.fmt.allocPrint(a, " It is the \"{s}\" tier of workflows/model-tiers.json.", .{slot.tier});
        return .{ .ok = false, .final = true, .tokens = tokens, .@"error" = try std.fmt.allocPrint(a, "{s} refused the request: {s}.{s} agent() takes another one as `model`.", .{ model, std.mem.trimEnd(u8, pi_errors.saidText(raw), "."), chosen }) };
    }

    /// A script can return while agents it did not wait for still work.
    fn stopAgents(self: *Runner) void {
        for (self.slots.items) |slot| slot.job.stop_requested.store(true, .release);
        for (self.slots.items) |slot| {
            while (!slot.job.getState().terminal()) iog.sleepNs(poll_ns) catch {};
        }
        self.slots.deinit(self.run.alloc);
        self.begun.deinit(self.run.alloc);
        self.slots = .empty;
        self.begun = .empty;
    }
};

/// What the script returned: a text as it is, anything else as readable JSON.
fn resultText(a: Allocator, value_json: ?[]const u8) ![]const u8 {
    const raw = value_json orelse return "The script returned nothing.";
    // The text is the engine's, and the engine ends before the result is read.
    if (depthOf(raw) > max_depth) return a.dupe(u8, raw);
    const value = try parse(Value, a, raw);
    return switch (value) {
        .string => |text| if (text.len == 0) "The script returned an empty text." else text,
        .null => "The script returned null.",
        else => try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 }),
    };
}

/// An error's text with the script's own line numbers, and without the frames
/// of the library.
fn ownLines(a: Allocator, text: []const u8, skipped: usize) ![]const u8 {
    const mark = "codemode.js:";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, mark) orelse {
            if (out.items.len != 0) try out.append(a, '\n');
            try out.appendSlice(a, line);
            continue;
        };
        const digits = line[at + mark.len ..];
        var end: usize = 0;
        while (end < digits.len and std.ascii.isDigit(digits[end])) end += 1;
        const number = std.fmt.parseInt(usize, digits[0..end], 10) catch continue;
        if (number <= skipped) continue;
        try out.print(a, "\n{s}script line {d}{s}", .{ line[0..at], number - skipped, digits[end..] });
    }
    return out.items;
}

fn stringOf(value: Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .string) found.string else null;
}

/// Runs the flow to its end on this thread and publishes how it ended. Takes
/// the request over.
fn drive(run: *subagents.Run, flow: *Flow, req: *Request, cancel: ?*tools.CancelSrc) void {
    defer {
        req.arena.deinit();
        run.alloc.destroy(req);
    }
    var runner = Runner{ .run = run, .flow = flow, .req = req, .outer = cancel, .scratch = .init(run.alloc) };
    defer runner.scratch.deinit();
    var end: Runner.End = runner.go() catch |err| if (runner.isCanceled())
        .{ .state = .stopped, .text = stopped_text }
    else
        .{ .state = .failed, .text = @errorName(err) };
    flow.result = finalText(run.alloc, flow, &runner, end) catch |err| blk: {
        // The result is lost, so the run did not succeed.
        end.state = .failed;
        break :blk run.alloc.dupe(u8, @errorName(err)) catch &.{};
    };
    flow.ended_ms = iog.unixMilli();
    flow.state.store(@backingInt(end.state), .release);
}

/// The tool's answer: the outcome in one line, the script's result, then what
/// the model has to know about gaps.
fn finalText(alloc: Allocator, flow: *Flow, runner: *Runner, end: Runner.End) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const took = try subagents.formatDuration(a, @max(0, iog.unixMilli() - flow.started_ms));
    {
        flow.hold();
        defer flow.release();
        const said = switch (end.state) {
            .done => "finished",
            .stopped => "was stopped",
            else => "failed",
        };
        const n = flow.members.items.len;
        try out.print(a, "Workflow \"{s}\" {s} ({d} agent{s}, {s}).\n\n", .{ flow.name.text(), said, n, if (n == 1) "" else "s", took });
    }
    var cut = @min(end.text.len, max_result_bytes);
    while (cut > 0 and cut < end.text.len and (end.text[cut] & 0xC0) == 0x80) cut -= 1;
    try out.appendSlice(a, end.text[0..cut]);
    if (cut < end.text.len) try out.print(a, "\n[The result is {d} bytes long and was cut here. Return less, or let an agent write it to a file.]", .{end.text.len});
    {
        flow.hold();
        defer flow.release();
        if (flow.log.items.len != 0) {
            try out.appendSlice(a, "\n\nLog:");
            for (flow.log.items) |line| try out.print(a, "\n- {s}", .{line});
        }
    }
    if (end.state != .done) try keptAnswers(a, &out, flow);
    if (runner.req.save and end.state == .done) {
        if (store.save(a, runner.req.dirs, .{ .name = runner.meta.name, .description = runner.meta.description, .script = runner.req.source })) |written| {
            try out.print(a, "\n\nSaved as {s}. Run it again with {{\"name\":\"{s}\"}} or /workflows {s}.", .{ written.path, runner.meta.name, runner.meta.name });
            if (written.replaced) try out.print(a, " The one it replaces is in {s}.bak.", .{std.fs.path.basename(written.path)});
        } else |err| switch (err) {
            error.NoProfile => try out.appendSlice(a, "\n\nNot saved: this run has no profile folder."),
            else => try out.print(a, "\n\nNot saved: {s}.", .{@errorName(err)}),
        }
    }
    return alloc.dupe(u8, out.items);
}

/// The answers of a run that did not reach its end. They are paid for.
fn keptAnswers(a: Allocator, out: *std.ArrayListUnmanaged(u8), flow: *Flow) !void {
    flow.hold();
    defer flow.release();
    var done: usize = 0;
    for (flow.members.items) |member| done += @intFromBool(member.job.getState() == .done);
    if (done == 0) return;
    const each = max_result_bytes / 2 / done;
    try out.appendSlice(a, "\n\nThe agents that finished said:");
    for (flow.members.items) |member| {
        if (member.job.getState() != .done) continue;
        const said = member.job.result orelse "";
        var end = @min(said.len, each);
        while (end > 0 and end < said.len and (said[end] & 0xC0) == 0x80) end -= 1;
        try out.print(a, "\n\n{s}:\n{s}{s}", .{ member.job.title.text(), said[0..end], if (end < said.len) "\u{2026}" else "" });
    }
}

pub const Launch = union(enum) { flow: *Flow, refused: []const u8 };

pub const Options = struct {
    call_id: []const u8 = "",
    background: bool = false,
    cancel: ?*tools.CancelSrc = null,
    /// Run on a thread of its own although the caller waits for it: the screen
    /// of a slash command has to stay alive.
    detached: bool = false,
};

/// Checks a call and starts it. A foreground flow is over when this returns.
/// A refusal is in `a`.
pub fn launch(a: Allocator, run: *subagents.Run, args: Value, opts: Options) !Launch {
    if (args != .object) return .{ .refused = "workflow: pass `script`, or the `name` of a saved workflow" };
    const dirs = run.agent_dirs orelse return .{ .refused = "workflow: this run has no profile and project folders" };
    const req = try run.alloc.create(Request);
    errdefer run.alloc.destroy(req);
    req.* = .{ .arena = .init(run.alloc), .dirs = dirs, .script = "", .source = "", .cfg = .{}, .tiers = .{}, .exclude = "", .concurrency = default_concurrency, .max_agents = default_max_agents };
    errdefer req.arena.deinit();
    const ra = req.arena.allocator();
    if (try fill(ra, req, args)) |why| {
        const text = try std.fmt.allocPrint(a, "workflow: {s}", .{why});
        req.arena.deinit();
        run.alloc.destroy(req);
        return .{ .refused = text };
    }
    const flow = try run.addFlow(.{
        .background = opts.background,
        .started_ms = iog.unixMilli(),
        .name = .from(stringOf(args, "name") orelse "workflow"),
    }, opts.call_id);
    if (opts.background or opts.detached) {
        flow.thread = std.Thread.spawn(.{}, drive, .{ run, flow, req, @as(?*tools.CancelSrc, null) }) catch |err| {
            flow.state.store(@backingInt(FlowState.failed), .release);
            return err;
        };
    } else drive(run, flow, req, opts.cancel);
    return .{ .flow = flow };
}

/// Resolves the arguments into the request. Returns what is wrong with them.
fn fill(a: Allocator, req: *Request, args: Value) !?[]const u8 {
    const script = stringOf(args, "script");
    const name = stringOf(args, "name");
    if (script == null and name == null) return "pass `script`, or the `name` of a saved workflow";
    if (script != null and name != null) return "pass either `script` or `name`, not both";
    const known = [_][]const u8{ "script", "name", "args", "save", "background", "concurrency", "maxAgents", "agentRetries", "agentTimeoutMs", "tokenBudget" };
    for (args.object.keys()) |key| {
        for (known) |one| {
            if (std.mem.eql(u8, key, one)) break;
        } else return try std.fmt.allocPrint(a, "there is no `{s}`. It takes script or name, args, save, background and concurrency", .{key});
    }
    const raw = if (script) |text| try a.dupe(u8, text) else blk: {
        const saved = store.load(a, req.dirs, name.?) catch |err| return try std.fmt.allocPrint(a, "the saved workflow \"{s}\" cannot be read ({s})", .{ name.?, @errorName(err) });
        break :blk (saved orelse return try unknownSaved(a, req.dirs, name.?)).script;
    };
    if (args.object.get("save")) |flag| req.save = flag == .bool and flag.bool;
    req.source = raw;
    req.script = switch (try prepare(a, raw)) {
        .code => |code| blk: {
            if (req.save and !code.has_meta) return "`save` needs `export const meta = { name: '...', description: '...' }` in the script";
            break :blk code.text;
        },
        .wrong => |why| return why,
    };
    const settings = store.read(store.Settings, a, req.dirs, "settings.json") catch |err|
        return try std.fmt.allocPrint(a, "the profile's workflows/settings.json cannot be read ({s})", .{@errorName(err)});
    req.tiers = store.read(store.Tiers, a, req.dirs, "model-tiers.json") catch |err|
        return try std.fmt.allocPrint(a, "the profile's workflows/model-tiers.json cannot be read ({s})", .{@errorName(err)});
    var exclude: std.ArrayListUnmanaged(u8) = .empty;
    try exclude.appendSlice(a, tool_name);
    if (settings.excludeSubagentTools) |own| {
        for (own) |tool| try exclude.print(a, ",{s}", .{tool});
    } else {
        // Every tool that starts an agent, here or on the hub.
        try exclude.appendSlice(a, ",subagent,bg_wait");
        for ([_][]const u8{ "subagent_spawn", "subagent_batch", "subagent_send", "supervisor_submit" }) |remote|
            try exclude.print(a, ",{s}", .{hub_tool.definitionFor(remote).?.public_name});
    }
    req.exclude = exclude.items;
    req.cfg = .{ .cwd = try a.dupe(u8, req.dirs.cwd), .agentRetries = @min(settings.defaultAgentRetries orelse 1, 5), .tokenBudget = settings.defaultTokenBudget };
    if (settings.defaultAgentTimeoutMs) |n| req.cfg.agentTimeoutMs = @intCast(std.math.clamp(n, 1, @as(u64, subagents.max_run_timeout_ms)));
    if (args.object.get("args")) |given| {
        if (tooDeep(given, max_depth)) return "`args` is nested too deep";
        const text = try std.json.Stringify.valueAlloc(a, given, .{});
        var own = try std.json.parseFromSliceLeaky(Value, a, text, .{});
        // Some models write the object as a text.
        if (own == .string) {
            const inner = std.mem.trim(u8, own.string, " \t\r\n");
            if (inner.len > 1 and (inner[0] == '{' or inner[0] == '[')) {
                if (depthOf(inner) > max_depth) return "`args` is nested too deep";
                own = std.json.parseFromSliceLeaky(Value, a, inner, .{}) catch own;
            }
        }
        req.cfg.args = own;
    }
    if (count(args, "agentRetries")) |n| req.cfg.agentRetries = @intCast(@min(n, 5));
    if (count(args, "agentTimeoutMs")) |n| req.cfg.agentTimeoutMs = @intCast(std.math.clamp(n, 1, @as(u64, subagents.max_run_timeout_ms)));
    if (count(args, "tokenBudget")) |n| req.cfg.tokenBudget = n;
    if (count(args, "maxAgents")) |n| req.max_agents = @intCast(std.math.clamp(n, 1, 1000));
    const wide: u64 = count(args, "concurrency") orelse if (settings.defaultConcurrency) |n| n else default_concurrency;
    req.concurrency = @intCast(std.math.clamp(wide, 1, max_concurrency));
    return null;
}

/// A whole number that is not negative, however JSON spells it.
fn count(args: Value, key: []const u8) ?u64 {
    return switch (args.object.get(key) orelse return null) {
        .integer => |n| std.math.cast(u64, n),
        .float => |f| if (std.math.isFinite(f) and f >= 0 and f < 1e15) @intFromFloat(f) else null,
        .string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

/// Waits for a background flow, like `Run.waitControlled` does for a job.
pub fn wait(flow: *Flow, deadline_ms: i64, cancel: ?*tools.CancelSrc) error{Canceled}!bool {
    while (flow.getState().live()) {
        if (cancel) |source| if (source.isCanceled()) return error.Canceled;
        if (iog.unixMilli() >= deadline_ms) return false;
        iog.sleepNs(poll_ns) catch {};
    }
    return true;
}

// ---------------------------------------------------------------------------
// The tool
// ---------------------------------------------------------------------------

/// The whole contract: a model that writes a script needs no other document.
pub const description =
    \\Run a workflow: a JavaScript script that gives parts of a task to agents and combines their answers. Use it when the user asks for a workflow or wants several agents on one task. The call returns when the script does; the user watches every agent and can stop it.
    \\
    \\A script:
    \\```js
    \\export const meta = { name: 'review_changes', description: 'Review the diff, then check each finding', phases: [{ title: 'Review' }, { title: 'Check' }] }
    \\phase('Review')
    \\const found = await parallel(['bugs', 'speed', 'tests'].map((topic) => () =>
    \\  agent(`Review the uncommitted git diff for ${topic}. List each problem with file:line and why.`, { label: topic })))
    \\phase('Check')
    \\return agent(`Check these findings against the code and keep the real ones:\n\n${found.filter(Boolean).join('\n\n')}`, { label: 'check' })
    \\```
    \\- `agent(prompt, { label, schema, agentType, model })` starts one agent. It has the normal tools in this project but knows only its prompt, so write everything it needs into it. Gives its answer as text, or null when it failed. With `schema` (a JSON Schema) it gives the checked value. `agentType` is a name from `subagent {"action":"list"}`; leave `model` out unless the user names one.
    \\- `parallel([() => agent(...), ...])` runs all and keeps the order; a failed one is null. `pipeline(items, stage1, stage2)` sends each item through the stages on its own; a stage gets `(previous, item, index)`.
    \\- `phase(title)`, `log(text)`, `args`, `cwd`; `workflow(name, args)` runs a saved one. Helpers: `verify(claim)`, `judgePanel(attempts)`, `retry(fn)`, `gate(fn, check)`, `loopUntilDry({ round })`.
    \\- Plain JavaScript: no imports, no files, no shell. Agents do the work. End with `return`.
;

pub const schema_json =
    \\{"type":"object","properties":{
    \\"script":{"type":"string","description":"The workflow script. Leave it out when you pass name."},
    \\"name":{"type":"string","description":"Run the saved workflow with this name."},
    \\"args":{"description":"The value the script reads as `args`."},
    \\"save":{"type":"boolean","description":"Keep the script under meta.name when it finishes, so that name runs it again."},
    \\"background":{"type":"boolean","description":"Return at once with an id and collect the result with bg_wait. Default false."},
    \\"concurrency":{"type":"integer","minimum":1,"maximum":16,"description":"Agents that work at the same time. Default 4."}
    \\}}
;

pub fn execute(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const run = ctx.subagents orelse return error.SubagentsUnavailable;
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const background = if (args == .object) if (args.object.get("background")) |flag| flag == .bool and flag.bool else false else false;
    const started = try launch(arena.allocator(), run, args, .{ .call_id = ctx.call_id, .background = background, .cancel = ctx.cancel });
    const flow = switch (started) {
        .flow => |flow| flow,
        .refused => |why| return .{ .text = try ctx.alloc.dupe(u8, why), .is_err = true },
    };
    const text = if (background)
        try std.fmt.allocPrint(ctx.alloc, "The workflow runs in the background as {s}. Collect its result with bg_wait({{ id: \"{s}\" }}).", .{ flow.id.text(), flow.id.text() })
    else
        try ctx.alloc.dupe(u8, flow.result);
    errdefer ctx.alloc.free(text);
    return .{ .text = text, .details_json = try json(ctx.alloc, flow), .is_err = !background and flow.getState() != .done };
}

pub const spec: plugin.Spec = .{
    .name = tool_name,
    .label = "Workflow",
    .description = description,
    .prompt_snippet = "Run a script you write that gives parts of a task to several agents and combines their answers",
    .prompt_guidelines = &.{"When the user asks for a workflow, write the script and call `workflow` with it. For one agent, use `subagent`."},
    .schema_json = schema_json,
    // It works with pz's own agents, so it is there when they are.
    .ext = .{ .package_tool = subagents.package_name },
    .plan = false,
    .network = true,
    .typebox = false,
    .handler = execute,
};
