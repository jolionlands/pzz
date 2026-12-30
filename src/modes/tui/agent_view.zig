//! Chat rows of agents and workflows: who works on what, what they do now and
//! how it ended, in place of the call's JSON.
//!
//!     ✓ scout #1  Survey the 2026 KV cache papers
//!       └ Done · 12 tools · 45.2k tokens · 1m10s
//!
//!     ● Workflow  Finish the worktree core
//!       ━━━━━━━━────────  1 of 2 accepted · 1 running
//!       ├ ✓ issue  implement · qwen4-35b-a3b · 15 turns · 408.1k tokens
//!       └ ● verify  test · qwen4-35b-a3b
//!
//! The `subagent` and `bg_wait` rows read `agent_stat.Details`; a workflow row
//! reads the hub's own result, and the call's tasks while there is none.
const std = @import("std");
const wc = @import("wcwidth.zig");
const ui = @import("subagents_ui.zig");
const tool_view = @import("tool_view.zig");
const agent_stat = @import("../../core/agent_stat.zig");
const short_text = @import("../../core/short_text.zig");
const workflow = @import("../../core/hub/workflow.zig");
const flows = @import("../../core/workflow.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Role = tool_view.Role;
const Builder = tool_view.Builder;
const Args = tool_view.Args;
pub const Stat = agent_stat.Stat;
pub const State = agent_stat.State;

const Title = short_text.Short(160);
/// Rows of a tree before the rest is a count; ctrl+o shows them all.
const tree_rows = 8;
/// Lines of an answer before the rest is a count.
const answer_rows = 4;

/// Agents of a workflow before the rest is a count.
const flow_rows = 12;

const What = union(enum) { agent, wait, flow, hub: Hub };
const Hub = struct { name: []const u8, call: workflow.Name };

/// What the rows call the hub's tools. A tool without a name here is not about
/// a run and keeps the plain row.
fn hubName(call: workflow.Name) ?[]const u8 {
    return switch (call) {
        .supervisor_submit => "Start workflow",
        .supervisor_status => "Workflow",
        .supervisor_results => "Workflow results",
        .supervisor_list => "Workflows",
        .supervisor_cancel => "Cancel workflow",
        .supervisor_resume => "Resume workflow",
        .subagent_spawn => "Start hub agent",
        .subagent_batch => "Start hub agents",
        .subagent_status => "Hub agents",
        .subagent_results => "Hub agent results",
        .subagent_send => "Message hub agent",
        .subagent_cancel => "Stop hub agent",
        .subagent_wait => "Wait for hub agents",
        .supervisor_config, .supervisor_resolve, .supervisor_configure, .context_read, .model_limits, .audit_calls, .subagent_stats => null,
    };
}

fn whatOf(name: []const u8) ?What {
    if (isAgent(name)) return .agent;
    if (std.mem.eql(u8, name, "bg_wait")) return .wait;
    if (isFlow(name)) return .flow;
    const call = workflow.resolve(name) orelse return null;
    return .{ .hub = .{ .name = hubName(call) orelse return null, .call = call } };
}

/// Whether the row is a workflow's.
pub fn isFlow(name: []const u8) bool {
    return std.mem.eql(u8, name, flows.tool_name);
}

/// Whether the row is one agent's.
pub fn isAgent(name: []const u8) bool {
    return std.mem.eql(u8, name, "subagent");
}

/// Whether this file draws the tool, so its rows are cut to the width again
/// when the screen changes.
pub fn draws(name: []const u8) bool {
    return whatOf(name) != null;
}

/// Writes the row and returns true, or returns false for a call it does not
/// describe (`{action:"list"}` is a plain list).
pub fn row(b: *Builder, a: Args, root: ?Value) Allocator.Error!bool {
    const what = whatOf(a.name) orelse return false;
    if (what == .agent and field(root, "action") != null) return false;
    var arena = std.heap.ArenaAllocator.init(b.alloc);
    defer arena.deinit();
    var r = Row{ .b = b, .w = @max(24, a.width orelse 100), .a = arena.allocator() };
    switch (what) {
        .agent => try agentRow(&r, a, root),
        .wait => if (try flowDetails(r.a, a.details_json)) |flow| try flowRow(&r, a, root, flow) else try waitRow(&r, a, root),
        .flow => try flowRow(&r, a, root, try flowDetails(r.a, a.details_json)),
        .hub => |hub| try hubRow(&r, a, root, hub),
    }
    return true;
}

/// One screen line at a time, cut to the width.
const Row = struct {
    b: *Builder,
    w: usize,
    x: usize = 0,
    a: Allocator,

    fn put(self: *Row, text: []const u8, role: ?Role) !void {
        return self.putWithin(text, role, self.w);
    }

    /// Writes `text` up to column `limit`, the last one an ellipsis when it is cut.
    fn putWithin(self: *Row, text: []const u8, role: ?Role, limit: usize) !void {
        if (self.x >= limit) return;
        const room = limit - self.x;
        const width = wc.strwidth(text);
        if (width <= room) {
            try self.b.put(text, role);
            self.x += width;
            return;
        }
        const cut = std.mem.trimEnd(u8, text[0..ui.prefixFitting(text, room - 1)], " ");
        try self.b.put(cut, role);
        try self.b.put("\u{2026}", role);
        self.x += wc.strwidth(cut) + 1;
    }

    fn print(self: *Row, comptime fmt: []const u8, args: anytype, role: ?Role) !void {
        try self.put(try std.fmt.allocPrint(self.a, fmt, args), role);
    }

    /// `text`, then `tail`: when both do not fit, the text gives way.
    fn putBefore(self: *Row, text: []const u8, role: ?Role, tail: []const u8, tail_role: ?Role) !void {
        const need = wc.strwidth(tail);
        const least = self.x + @min(12, wc.strwidth(text));
        if (least + need <= self.w) {
            try self.putWithin(text, role, self.w - need);
            try self.put(tail, tail_role);
        } else try self.put(text, role);
    }

    fn next(self: *Row) !void {
        try self.b.newline();
        self.x = 0;
    }
};

// -- one agent ---------------------------------------------------------------

fn details(a: Allocator, raw: ?[]const u8) Allocator.Error!?agent_stat.Details {
    const parsed = std.json.parseFromSliceLeaky(agent_stat.Details, a, raw orelse return null, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Another program's record of this tool: the row reads the call.
        else => return null,
    };
    return if (parsed.agents.len == 0 and parsed.workflows.len == 0) null else parsed;
}

/// The id of the job a `subagent` result is about.
pub fn jobId(alloc: Allocator, raw: ?[]const u8) Allocator.Error!?short_text.Short(32) {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const known = (try details(arena.allocator(), raw)) orelse return null;
    if (known.agents.len == 0) return null;
    return .from(known.agents[0].id);
}

fn agentRow(r: *Row, a: Args, root: ?Value) !void {
    const known = try details(r.a, a.details_json);
    const stat: Stat = if (known != null and known.?.agents.len != 0) known.?.agents[0] else .{
        .agent = string(root, "agent") orelse "agent",
        .title = try titled(r.a, string(root, "task") orelse ""),
        .model = string(root, "model") orelse "",
        .state = if (a.result) |res| (if (res.is_err) .failed else .done) else .running,
    };
    try face(r, stat);
    try r.next();
    try r.put("  \u{2514} ", .dim);
    if (stat.state.live()) {
        // The live strip shows what it does. A record from a saved session
        // knows only that it was started.
        const followed = a.live or a.result == null;
        try r.put(if (!followed) "Started in the background" else if (stat.background) "Working in the background" else "Working", .muted);
    } else {
        try outcome(r, stat);
        // A foreground call answers with the reason itself.
        if (stat.background and stat.err.len != 0) {
            try r.next();
            try r.put("    ", null);
            try r.put(stat.err, .err);
        }
    }
    const res = a.result orelse return;
    if (a.expanded) {
        const task = string(root, "task") orelse "";
        if (task.len != 0) try section(r, "Task", task, .muted);
    }
    // The text of a background call tells the model how to collect the answer.
    const said = known == null or (!stat.background and stat.state != .canceled);
    if (said or a.expanded) try answer(r, res, res.output, a.expanded);
}

/// `● scout #1  Survey the papers`
fn face(r: *Row, s: Stat) !void {
    const mark = markOf(s.state);
    try r.put(mark.glyph, mark.role);
    try r.put(" ", null);
    try r.put(s.agent, .title);
    if (s.id.len != 0) try r.print(" #{s}", .{shortId(s.id)}, .dim);
    if (s.title.len == 0) return;
    try r.put("  ", null);
    try r.put(s.title, .output);
}

/// How it ended and what that took.
fn outcome(r: *Row, s: Stat) !void {
    try r.put(ended(s.state), markOf(s.state).role);
    try r.put(try spentAlloc(r.a, s), .dim);
}

/// ` · 14 tools · 45.2k tokens · 1m12s`
fn spentAlloc(a: Allocator, s: Stat) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (s.tools != 0) try out.print(a, " \u{b7} {d} tool{s}", .{ s.tools, plural(s.tools) });
    if (s.tokens != 0) try out.print(a, " \u{b7} {f} tokens", .{Count{ .n = s.tokens }});
    if (s.ms >= 1000) try out.print(a, " \u{b7} {f}", .{ui.Duration{ .seconds = s.ms / 1000 }});
    return out.items;
}

// -- waiting -----------------------------------------------------------------

fn waitRow(r: *Row, a: Args, root: ?Value) !void {
    const known = try details(r.a, a.details_json);
    const res = a.result orelse {
        try r.put("\u{25cf} ", .path);
        if (string(root, "id")) |id| {
            try r.print("Waiting for agent #{s}", .{shortId(id)}, .title);
        } else try r.put("Waiting for the agents", .title);
        if (a.started_ms) |start| if (a.now_ms - start >= 1000)
            try r.print(" \u{b7} {f}", .{ui.Duration{ .seconds = @intCast(@divFloor(a.now_ms - start, 1000)) }}, .dim);
        return;
    };
    const d = known orelse {
        try r.put(if (res.is_err) "\u{2717} " else "\u{2713} ", if (res.is_err) .err else .ok);
        try r.put(if (res.is_err) "Could not wait for the agents" else "No agents to wait for", .title);
        if (res.is_err or a.expanded) try answer(r, res, res.output, a.expanded);
        return;
    };
    var working: usize = 0;
    var bad: usize = 0;
    for (d.agents) |s| {
        if (s.state.live()) working += 1 else if (s.state != .done) bad += 1;
    }
    for (d.workflows) |s| {
        if (s.state.live()) working += 1 else if (s.state != .done) bad += 1;
    }
    const total = d.agents.len + d.workflows.len;
    const noun = if (d.workflows.len == 0) "agent" else if (d.agents.len == 0) "workflow" else "run";
    const over = total - working;
    const mark: Mark = if (bad != 0) markOf(.failed) else if (working != 0) .{ .glyph = "\u{25cf}", .role = .path } else markOf(.done);
    try r.put(mark.glyph, mark.role);
    if (over != 0) {
        try r.print(" {d} {s}{s} finished", .{ over, noun, plural(over) }, .title);
        if (bad != 0) try r.print(" \u{b7} {d} without an answer", .{bad}, .err);
    }
    if (working != 0) {
        try r.put(if (over != 0) " \u{b7} " else " ", .dim);
        try r.print("{d} still working", .{working}, if (over != 0) .muted else .title);
    }
    const shown = if (a.expanded) d.agents.len else @min(d.agents.len, tree_rows);
    for (d.agents[0..shown], 1..) |s, n| {
        try r.next();
        try branch(r, n == total);
        const face_mark = markOf(s.state);
        try r.put(face_mark.glyph, face_mark.role);
        try r.put(" ", null);
        try r.put(s.agent, .title);
        if (s.id.len != 0) try r.print(" #{s}", .{shortId(s.id)}, .dim);
        try r.put("  ", null);
        const spent = try spentAlloc(r.a, s);
        const tail = if (s.state == .done) spent else try std.fmt.allocPrint(r.a, " \u{b7} {s}{s}", .{ if (s.state.live()) "still working" else ended(s.state), spent });
        try r.putBefore(s.title, .output, tail, if (s.state == .failed or s.state == .timed_out) .err else .dim);
    }
    for (d.workflows, 1..) |s, n| {
        try r.next();
        try branch(r, n == d.workflows.len and shown == d.agents.len);
        const mark_of = markOf(s.state);
        try r.put(mark_of.glyph, mark_of.role);
        try r.put(" Workflow ", .title);
        const tail = try std.fmt.allocPrint(r.a, " \u{b7} {s} \u{b7} {d} agent{s}", .{ if (s.state.live()) "still working" else if (s.state == .done) "done" else ended(s.state), s.agents, plural(s.agents) });
        try r.putBefore(s.name, .path, tail, if (s.state == .failed) .err else .dim);
    }
    try more(r, d.agents.len - shown, "agent");
    if (a.expanded) return answer(r, res, res.output, true);
    // One agent's answer is what the wait was for: show how it starts. The
    // text in front of it repeats the lines above.
    if (d.agents.len != 1 or working != 0) return;
    const at = std.mem.indexOf(u8, res.output, "\n\n") orelse return;
    const line = std.mem.indexOfScalarPos(u8, res.output, at + 2, '\n') orelse return;
    try answer(r, res, res.output[line + 1 ..], false);
}

// -- workflows ---------------------------------------------------------------

fn flowDetails(a: Allocator, raw: ?[]const u8) Allocator.Error!?flows.Record {
    const Head = struct { workflow: ?flows.Record = null };
    const parsed = std.json.parseFromSliceLeaky(Head, a, raw orelse return null, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parsed.workflow;
}

/// The id of the workflow a `workflow` result is about.
pub fn flowId(alloc: Allocator, raw: ?[]const u8) Allocator.Error!?short_text.Short(32) {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return .from(((try flowDetails(arena.allocator(), raw)) orelse return null).id);
}

fn flowMark(state: flows.FlowState) Mark {
    return switch (state) {
        .running => markOf(.running),
        .done => markOf(.done),
        .failed => markOf(.failed),
        .stopped => markOf(.canceled),
    };
}

///     ✓ Workflow review_changes  Review the diff, then check each finding
///       Review
///         ✓ bugs · 12 tools · 20.1k tokens · 1m02s
///         ✗ speed · Timed out · 30m00s
///       Check
///         ✓ check · 3 tools · 9.8k tokens · 21s
///       Done · 3 agents · 41.2k tokens · 31m25s
fn flowRow(r: *Row, a: Args, root: ?Value, known: ?flows.Record) !void {
    // A refusal has no record, and neither has the result of another program.
    const plain: flows.FlowState = if (a.result) |res| (if (res.is_err) .failed else .done) else .running;
    const flow = known orelse flows.Record{ .name = string(root, "name") orelse "", .state = plain };
    const mark = flowMark(flow.state);
    try r.put(mark.glyph, mark.role);
    try r.put(" Workflow", .title);
    if (flow.name.len != 0 and !std.mem.eql(u8, flow.name, "workflow")) {
        try r.put(" ", null);
        try r.put(flow.name, .path);
    }
    if (flow.description.len != 0) {
        try r.put("  ", null);
        try r.put(flow.description, .output);
    }
    var left: usize = if (a.expanded) flow.agents.len else flow_rows;
    var hidden: usize = 0;
    try flowPart(r, flow, null, &left, &hidden);
    for (flow.phases, 0..) |title, i| {
        try r.next();
        const now = flow.state.live() and flow.phase == @as(u8, @intCast(@min(i, 255)));
        try r.put("  ", null);
        try r.put(title, if (now) .title else .muted);
        try flowPart(r, flow, @intCast(@min(i, 255)), &left, &hidden);
    }
    if (hidden != 0) {
        try r.next();
        try r.print("    \u{2026} {d} more agent{s} (", .{ hidden, plural(hidden) }, .muted);
        try r.put("ctrl+o", .dim);
        try r.put(" to expand)", .muted);
    }
    const res = a.result orelse return;
    if (known != null and flow.state.live()) {
        try r.next();
        try r.put("  ", null);
        try r.put(if (a.live) "Working in the background" else "Started in the background", .muted);
        return;
    }
    if (known != null) {
        var total = Stat{ .ms = flow.ms };
        for (flow.agents) |one| total.tokens +|= one.stat.tokens;
        try r.next();
        try r.put("  ", null);
        try r.put(switch (flow.state) {
            .done => "Done",
            .stopped => "Stopped",
            else => "Failed",
        }, mark.role);
        if (flow.agents.len != 0) try r.print(" \u{b7} {d} agent{s}", .{ flow.agents.len, plural(flow.agents.len) }, .dim);
        try r.put(try spentAlloc(r.a, total), .dim);
    }
    if (a.expanded) {
        const script = string(root, "script") orelse "";
        if (script.len != 0) try section(r, "Script", script, .muted);
        return answer(r, res, res.output, true);
    }
    // The answer's first line repeats what stands above it.
    const at = if (known == null) null else std.mem.indexOf(u8, res.output, "\n\n");
    if (flow.background and std.mem.eql(u8, a.name, flows.tool_name)) return;
    try answer(r, res, if (at) |i| res.output[i + 2 ..] else res.output, false);
}

/// The agents of one phase, or the ones that stand outside of every phase.
fn flowPart(r: *Row, flow: flows.Record, phase: ?u8, left: *usize, hidden: *usize) !void {
    for (flow.agents) |one| {
        const own: ?u8 = if (one.phase) |i| (if (i < flow.phases.len) i else null) else null;
        if (own != phase) continue;
        if (left.* == 0) {
            hidden.* += 1;
            continue;
        }
        left.* -= 1;
        try r.next();
        try r.put(if (phase == null) "  " else "    ", null);
        const mark = markOf(one.stat.state);
        try r.put(mark.glyph, mark.role);
        try r.put(" ", null);
        const spent = if (one.stat.state.live()) "" else try spentAlloc(r.a, one.stat);
        const tail = if (one.stat.state == .done or one.stat.state.live()) spent else try std.fmt.allocPrint(r.a, " \u{b7} {s}{s}", .{ ended(one.stat.state), spent });
        try r.putBefore(if (one.stat.title.len != 0) one.stat.title else one.stat.agent, .output, tail, if (one.stat.state == .failed or one.stat.state == .timed_out) .err else .dim);
    }
}

// -- the hub's workflows -----------------------------------------------------

const Mark = struct { glyph: []const u8, role: Role };

const Group = enum { done, active, waiting, bad };
const groups_len = @typeInfo(Group).@"enum".field_names.len;
const Look = struct { mark: Mark, group: Group };

const looks = std.StaticStringMap(Look).initComptime(blk: {
    const ok: Look = .{ .mark = .{ .glyph = "\u{2713}", .role = .ok }, .group = .done };
    const active: Look = .{ .mark = .{ .glyph = "\u{25cf}", .role = .path }, .group = .active };
    const waiting: Look = .{ .mark = .{ .glyph = "\u{25cb}", .role = .dim }, .group = .waiting };
    const bad: Look = .{ .mark = .{ .glyph = "\u{2717}", .role = .err }, .group = .bad };
    const held: Look = .{ .mark = .{ .glyph = "!", .role = .warn }, .group = .bad };
    const stopped: Look = .{ .mark = .{ .glyph = "\u{25a0}", .role = .warn }, .group = .bad };
    break :blk .{
        .{ "accepted", ok },             .{ "done", ok },                 .{ "completed", ok },
        .{ "complete", ok },             .{ "running", active },          .{ "reviewing", active },
        .{ "verifying", active },        .{ "pending", waiting },         .{ "queued", waiting },
        .{ "waiting", waiting },         .{ "submitted", waiting },       .{ "failed", bad },
        .{ "error", bad },               .{ "timed_out", bad },           .{ "completed_with_failures", bad },
        .{ "blocked", held },            .{ "needs_human", held },        .{ "recovery_required", held },
        .{ "recovery_scheduled", held }, .{ "cancelled", stopped },       .{ "canceled", stopped },
    };
});

const unknown_look: Look = .{ .mark = .{ .glyph = "\u{25cf}", .role = .muted }, .group = .waiting };

fn look(state: []const u8) Look {
    return looks.get(state) orelse unknown_look;
}

/// The counters a run or a batch reports, in reading order.
const counters = [_]struct { key: []const u8, said: []const u8, group: Group }{
    .{ .key = "accepted", .said = "accepted", .group = .done },
    .{ .key = "done", .said = "done", .group = .done },
    .{ .key = "running", .said = "running", .group = .active },
    .{ .key = "reviewing", .said = "in review", .group = .active },
    .{ .key = "pending", .said = "waiting", .group = .waiting },
    .{ .key = "queued", .said = "queued", .group = .waiting },
    .{ .key = "waiting", .said = "waiting", .group = .waiting },
    .{ .key = "failed", .said = "failed", .group = .bad },
    .{ .key = "blocked", .said = "blocked", .group = .bad },
    .{ .key = "cancelled", .said = "cancelled", .group = .bad },
    .{ .key = "rejected", .said = "refused", .group = .bad },
    .{ .key = "needs_human", .said = "for you to decide", .group = .bad },
};

fn hubRow(r: *Row, a: Args, root: ?Value, hub: Hub) !void {
    const failed = if (a.result) |res| res.is_err else false;
    const found: ?Value = if (a.result) |res| try parse(r.a, a.details_json) orelse try parse(r.a, res.output) else null;
    const said = string(found, "state");
    const mark: Mark = if (failed)
        .{ .glyph = "\u{2717}", .role = .err }
    else if (a.result == null)
        .{ .glyph = "\u{25cf}", .role = .path }
    else if (said) |state| look(state).mark else .{ .glyph = "\u{2713}", .role = .ok };
    try r.put(mark.glyph, mark.role);
    try r.put(" ", null);
    try r.put(hub.name, .title);
    const goal = try titled(r.a, string(found, "objective") orelse string(root, "objective") orelse
        string(field(root, "manifest"), "objective") orelse string(root, "task") orelse string(root, "message") orelse "");
    if (goal.len != 0) {
        try r.put("  ", null);
        try r.put(goal, .output);
    } else if (string(root, "run_id") orelse string(root, "batch_id") orelse string(root, "session_id")) |id| {
        try r.put("  ", null);
        try r.put(id, .dim);
    }
    const res = a.result orelse return tasksOf(r, a, asked(root));
    if (failed) return answer(r, res, res.output, a.expanded);

    var told = try progress(r, found);
    const listed = firstArray(found, &.{ "tasks", "active_tasks", "sessions", "entries", "results", "runs" });
    if (listed.len != 0) {
        try tasksOf(r, a, listed);
        told = true;
    } else if (asked(root).len != 0) {
        try tasksOf(r, a, asked(root));
        told = true;
    }
    // A result in a shape this row does not know is shown as it came.
    if (!told or a.expanded) try answer(r, res, res.output, a.expanded);
}

/// The tasks the call itself names.
fn asked(root: ?Value) []const Value {
    const own = firstArray(root, &.{"tasks"});
    if (own.len != 0) return own;
    return firstArray(field(root, "manifest"), &.{"tasks"});
}

/// The bar and the counters of one run or batch. False when the result has none.
fn progress(r: *Row, found: ?Value) !bool {
    var total: u64 = 0;
    var groups: [groups_len]u64 = @splat(0);
    var parts: std.ArrayListUnmanaged(u8) = .empty;
    for (counters) |counter| {
        const n = number(found, counter.key) orelse continue;
        if (n == 0) continue;
        // The hub is another program: its numbers are not trusted to add up.
        total +|= n;
        groups[@backingInt(counter.group)] +|= n;
        if (parts.items.len != 0) try parts.appendSlice(r.a, " \u{b7} ");
        try parts.print(r.a, "{d} {s}", .{ n, counter.said });
    }
    if (total == 0) return false;
    try r.next();
    try r.put("  ", null);
    const whole = number(found, "total") orelse total;
    // Only the counters of one run add up to a whole worth a bar.
    if (string(found, "run_id") != null or string(found, "batch_id") != null) {
        try bar(r, &groups, @max(whole, total));
        try r.put("  ", null);
        if (whole > 1) try r.print("{d} of {d} done \u{b7} ", .{ groups[@backingInt(Group.done)], whole }, .output);
    }
    try r.put(parts.items, .muted);
    return true;
}

const bar_cells = 16;

fn bar(r: *Row, groups: []const u64, total: u64) !void {
    const roles = [_]struct { group: Group, role: Role }{
        .{ .group = .done, .role = .ok },
        .{ .group = .bad, .role = .err },
        .{ .group = .active, .role = .path },
    };
    var left: u64 = bar_cells;
    for (roles) |part| {
        const n = groups[@backingInt(part.group)];
        if (n == 0) continue;
        // A lone task of many still gets a cell.
        const cells: u64 = @min(left, @max(1, @as(u128, n) * bar_cells / total));
        for (0..cells) |_| try r.put("\u{2501}", part.role);
        left -= cells;
    }
    for (0..left) |_| try r.put("\u{2500}", .dim);
}

fn tasksOf(r: *Row, a: Args, tasks: []const Value) !void {
    const shown = if (a.expanded) tasks.len else @min(tasks.len, tree_rows);
    for (tasks[0..shown], 1..) |task, n| {
        try r.next();
        try branch(r, n == tasks.len);
        const state = string(task, "state") orelse string(task, "status") orelse "";
        const mark: Mark = if (state.len == 0) .{ .glyph = "\u{25cb}", .role = .dim } else look(state).mark;
        try r.put(mark.glyph, mark.role);
        try r.put(" ", null);
        const id = string(task, "id") orelse string(task, "run_id") orelse string(task, "session_id") orelse "";
        const text = if (task == .string) task.string else string(task, "title") orelse string(task, "objective") orelse string(task, "task") orelse string(task, "prompt") orelse "";
        const name = try titled(r.a, text);
        const spent = try taskSpent(r.a, task, state);
        if (id.len != 0) try r.put(id, .title);
        if (name.len != 0) {
            if (id.len != 0) try r.put("  ", null);
            try r.putBefore(name, .output, spent, .dim);
        } else try r.put(spent, .dim);
    }
    try more(r, tasks.len - shown, "task");
}

/// ` · implement · qwen4-35b-a3b · 15 turns · 408.1k tokens · attempt 2`
fn taskSpent(a: Allocator, task: Value, state: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    // The mark says done, running and waiting; the other states need a word.
    if (state.len != 0 and look(state).group == .bad) try out.print(a, " \u{b7} {s}", .{state});
    if (string(task, "task_kind")) |kind| try out.print(a, " \u{b7} {s}", .{kind});
    if (string(task, "current_model") orelse string(task, "assigned_model") orelse string(task, "model")) |model|
        try out.print(a, " \u{b7} {s}", .{model});
    if (number(task, "turns")) |n| if (n != 0) try out.print(a, " \u{b7} {d} turn{s}", .{ n, plural(n) });
    const tokens = (number(task, "tokens_in") orelse 0) +| (number(task, "tokens_out") orelse 0);
    if (tokens != 0) try out.print(a, " \u{b7} {f} tokens", .{Count{ .n = tokens }});
    if (number(task, "attempts")) |n| if (n > 1) try out.print(a, " \u{b7} attempt {d}", .{n});
    return out.items;
}

// -- shared pieces -----------------------------------------------------------

fn branch(r: *Row, last: bool) !void {
    try r.put(if (last) "  \u{2514} " else "  \u{251c} ", .dim);
}

fn more(r: *Row, hidden: usize, what: []const u8) !void {
    if (hidden == 0) return;
    try r.next();
    try r.print("  \u{2514} {d} more {s}{s} (", .{ hidden, what, plural(hidden) }, .muted);
    try r.put("ctrl+o", .dim);
    try r.put(" to expand)", .muted);
}

/// How an answer starts, or all of it.
fn answer(r: *Row, res: tool_view.Result, text: []const u8, expanded: bool) !void {
    const body = std.mem.trim(u8, text, " \t\r\n");
    if (body.len == 0) return;
    const role: Role = if (res.is_err) .err else .output;
    if (expanded) return section(r, if (res.is_err) "Error" else "Result", body, role);
    var lines = std.mem.splitScalar(u8, body, '\n');
    var shown: usize = 0;
    var hidden: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (shown == answer_rows) {
            hidden += 1;
            continue;
        }
        // Four rows are too few to spend on blank ones.
        if (line.len == 0) continue;
        try r.next();
        try r.put("    ", null);
        try r.put(line, role);
        shown += 1;
    }
    if (hidden == 0) return;
    try r.next();
    try r.print("    \u{2026} {d} more line{s} (", .{ hidden, plural(hidden) }, .muted);
    try r.put("ctrl+o", .dim);
    try r.put(" to expand)", .muted);
}

fn section(r: *Row, name: []const u8, text: []const u8, role: Role) !void {
    try r.next();
    try r.next();
    try r.put("    ", null);
    try r.put(name, .title);
    try r.next();
    const body = std.mem.trimEnd(u8, text, " \t\r\n");
    try r.b.putLinesRolePad(body, std.mem.count(u8, body, "\n") + 1, true, role, 4);
}

pub fn markOf(state: State) Mark {
    return switch (state) {
        .running, .replying, .finishing => .{ .glyph = "\u{25cf}", .role = .path },
        .stopping, .canceled => .{ .glyph = "\u{25a0}", .role = .warn },
        .done => .{ .glyph = "\u{2713}", .role = .ok },
        .failed, .timed_out => .{ .glyph = "\u{2717}", .role = .err },
    };
}

pub fn ended(state: State) []const u8 {
    return switch (state) {
        .done => "Done",
        .failed => "Failed",
        .timed_out => "Timed out",
        .canceled => "Stopped",
        else => "Working",
    };
}

pub fn shortId(id: []const u8) []const u8 {
    const prefix = "subagent-";
    return if (std.mem.startsWith(u8, id, prefix)) id[prefix.len..] else id;
}

fn plural(n: u64) []const u8 {
    return if (n == 1) "" else "s";
}

/// `950`, `45.2k`, `1.3M`.
pub const Count = struct {
    n: u64,

    pub fn format(self: Count, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const unit: u64 = if (self.n >= 999_950) 1_000_000 else if (self.n >= 1000) 1000 else return w.print("{d}", .{self.n});
        const tenths = (self.n +| unit / 20) / (unit / 10);
        try w.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, @as(u8, if (unit == 1000) 'k' else 'M') });
    }
};

/// Room for the longest sentence `doing` writes.
pub const doing_len = 320;

const Verb = struct { said: []const u8, path: bool = false, detail: bool = true };
const verbs = std.StaticStringMap(Verb).initComptime(.{
    .{ "read", Verb{ .said = "Reading", .path = true } },
    .{ "write", Verb{ .said = "Writing", .path = true } },
    .{ "edit", Verb{ .said = "Editing", .path = true } },
    .{ "apply_patch", Verb{ .said = "Editing files", .detail = false } },
    .{ "bash", Verb{ .said = "Running" } },
    .{ "powershell", Verb{ .said = "Running" } },
    .{ "grep", Verb{ .said = "Searching for" } },
    .{ "find", Verb{ .said = "Finding" } },
    .{ "ls", Verb{ .said = "Listing", .path = true } },
    .{ "web_search", Verb{ .said = "Searching the web for" } },
    .{ "fetch_content", Verb{ .said = "Fetching" } },
    .{ "web_fetch", Verb{ .said = "Fetching" } },
    .{ "codemode", Verb{ .said = "Running a script", .detail = false } },
    .{ "todo_write", Verb{ .said = "Updating its plan", .detail = false } },
    .{ "todo_read", Verb{ .said = "Checking its plan", .detail = false } },
    .{ "subagent", Verb{ .said = "Asking" } },
    .{ "bg_wait", Verb{ .said = "Waiting for its agents", .detail = false } },
    .{ "retry", Verb{ .said = "Trying again" } },
});

/// What a running agent does, as one short sentence.
pub fn doing(buf: *[doing_len]u8, state: State, tool: []const u8, detail: []const u8) []const u8 {
    switch (state) {
        .stopping => return "Stopping",
        .finishing => return "Finishing",
        .replying => return "Writing the answer",
        else => {},
    }
    if (tool.len == 0) return "Thinking";
    var w = std.Io.Writer.fixed(buf);
    sentence(&w, tool, detail) catch {};
    return w.buffered();
}

fn sentence(w: *std.Io.Writer, tool: []const u8, detail: []const u8) !void {
    const verb = verbs.get(tool) orelse {
        // `mcp__server__tool` reads as the server and its tool.
        if (std.mem.startsWith(u8, tool, "mcp__")) {
            const rest = tool["mcp__".len..];
            if (std.mem.indexOf(u8, rest, "__")) |at| {
                try w.print("{s}: {s}", .{ rest[0..at], rest[at + 2 ..] });
            } else try w.writeAll(rest);
        } else try w.writeAll(tool);
        if (detail.len != 0) try w.print(" {s}", .{detail});
        return;
    };
    try w.writeAll(verb.said);
    if (!verb.detail or detail.len == 0) return;
    try w.print(" {s}", .{if (verb.path) shortPath(detail) else bareUrl(detail)});
}

/// The end of a long path names the file, so the front goes.
fn shortPath(path: []const u8) []const u8 {
    if (path.len <= 48) return path;
    var from = path.len;
    var parts: usize = 0;
    while (from > 0) : (from -= 1) {
        if (path[from - 1] != '/' and path[from - 1] != '\\') continue;
        parts += 1;
        if (parts == 3) break;
    }
    return path[from..];
}

fn bareUrl(text: []const u8) []const u8 {
    for ([_][]const u8{ "https://www.", "http://www.", "https://", "http://" }) |scheme| {
        if (std.mem.startsWith(u8, text, scheme)) return text[scheme.len..];
    }
    return text;
}

// -- JSON --------------------------------------------------------------------

fn titled(a: Allocator, text: []const u8) ![]const u8 {
    return a.dupe(u8, Title.from(short_text.title(text)).text());
}

fn parse(a: Allocator, raw: ?[]const u8) Allocator.Error!?Value {
    const text = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (text.len < 2 or (text[0] != '{' and text[0] != '[')) return null;
    const value = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // `{}` is what an adapter writes for a result without details.
    return if (value == .object and value.object.count() == 0) null else value;
}

fn field(from: ?Value, key: []const u8) ?Value {
    const value = from orelse return null;
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .null) null else found;
}

fn string(from: ?Value, key: []const u8) ?[]const u8 {
    const found = field(from, key) orelse return null;
    return if (found == .string and found.string.len != 0) found.string else null;
}

fn number(from: ?Value, key: []const u8) ?u64 {
    const found = field(from, key) orelse return null;
    return switch (found) {
        .integer => |n| std.math.cast(u64, n),
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

/// The first of `keys` that holds a filled array; a bare array is its own list.
fn firstArray(from: ?Value, keys: []const []const u8) []const Value {
    if (from) |value| if (value == .array) return value.array.items;
    for (keys) |key| {
        const found = field(from, key) orelse continue;
        if (found == .array and found.array.items.len != 0) return found.array.items;
    }
    return &.{};
}

// -- tests -------------------------------------------------------------------

const testing = std.testing;

fn expectRow(args: Args, want: []const u8) !void {
    var made = try tool_view.render(testing.allocator, args);
    defer made.deinit(testing.allocator);
    try testing.expectEqualStrings(want, made.text);
    for (made.spans) |span| try testing.expect(span.start < span.end and span.end <= made.text.len);
}

test "an agent row follows its job from the call to the answer" {
    const call = "{\"agent\":\"scout\",\"task\":\"## Survey the KV cache papers\\nFind all of 2026.\",\"async\":true}";
    try expectRow(.{ .name = "subagent", .args_json = call, .width = 80 },
        \\● scout  Survey the KV cache papers
        \\  └ Working
    );
    const said = "Async: scout [subagent-1]\n\nThe async run is detached.";
    const working =
        \\{"agents":[{"agent":"scout","id":"subagent-1","title":"Survey the KV cache papers","state":"running","background":true,
        \\"tools":12,"tokens":45231,"ms":70000}]}
    ;
    try expectRow(.{ .name = "subagent", .args_json = call, .result = .{ .output = said }, .details_json = working, .live = true, .width = 80 },
        \\● scout #1  Survey the KV cache papers
        \\  └ Working in the background
    );
    // The same record read back from a saved session promises no live work.
    try expectRow(.{ .name = "subagent", .args_json = call, .result = .{ .output = said }, .details_json = working, .width = 80 },
        \\● scout #1  Survey the KV cache papers
        \\  └ Started in the background
    );
    try expectRow(.{ .name = "subagent", .args_json = call, .result = .{ .output = said }, .live = true, .width = 44, .details_json =
        \\{"agents":[{"agent":"scout","id":"subagent-1","title":"Survey the KV cache papers","state":"timed_out","background":true,"tools":1,"ms":1800000,"err":"child_timeout: no answer"}]}
    },
        \\✗ scout #1  Survey the KV cache papers
        \\  └ Timed out · 1 tool · 30m00s
        \\    child_timeout: no answer
    );
}

test "a foreground agent shows how its answer starts, and all of it when expanded" {
    const call = "{\"agent\":\"reviewer\",\"task\":\"Check the branch\"}";
    const details_json =
        \\{"agents":[{"agent":"reviewer","id":"subagent-2","title":"Check the branch","state":"done","tools":3,"tokens":999,"ms":4200}]}
    ;
    const text = "The branch is ready.\n\none\ntwo\nthree\nfour\nfive\n";
    try expectRow(.{ .name = "subagent", .args_json = call, .result = .{ .output = text }, .details_json = details_json, .width = 60 },
        \\✓ reviewer #2  Check the branch
        \\  └ Done · 3 tools · 999 tokens · 4s
        \\    The branch is ready.
        \\    one
        \\    two
        \\    three
        \\    … 2 more lines (ctrl+o to expand)
    );
    try expectRow(.{ .name = "subagent", .args_json = call, .result = .{ .output = "Fine.\n" }, .details_json = details_json, .expanded = true, .width = 60 },
        \\✓ reviewer #2  Check the branch
        \\  └ Done · 3 tools · 999 tokens · 4s
        \\
        \\    Task
        \\    Check the branch
        \\
        \\    Result
        \\    Fine.
    );
    // A refused call has no job: the reason is the row.
    try expectRow(.{ .name = "subagent", .args_json = call, .result = .{ .output = "Unknown agent: reviewer", .is_err = true }, .width = 60 },
        \\✗ reviewer  Check the branch
        \\  └ Failed
        \\    Unknown agent: reviewer
    );
}

test "a wait lists the agents and how each one ended" {
    try expectRow(.{ .name = "bg_wait", .args_json = "{\"id\":\"subagent-3\"}", .started_ms = 1000, .now_ms = 13_000, .width = 60 }, "● Waiting for agent #3 · 12s");
    try expectRow(.{ .name = "bg_wait", .args_json = "{\"all\":true}", .result = .{ .output = "Waited 1m12s for 2 async run(s)." }, .width = 70, .details_json =
        \\{"agents":[{"agent":"scout","id":"subagent-1","title":"Survey the papers","state":"done","background":true,"tools":14,"tokens":45231,"ms":72000},
        \\{"agent":"scout","id":"subagent-2","title":"Compare the many transform codings of the survey","state":"failed","background":true,"ms":3000}]}
    },
        \\✗ 2 agents finished · 1 without an answer
        \\  ├ ✓ scout #1  Survey the papers · 14 tools · 45.2k tokens · 1m12s
        \\  └ ✗ scout #2  Compare the many transform codings of t… · Failed · 3s
    );
    try expectRow(.{ .name = "bg_wait", .args_json = "{\"id\":\"subagent-1\"}", .width = 60, .result = .{
        .output = "Waited 5s for run \"subagent-1\". Outcome: 1 complete.\n\nscout [subagent-1] complete\nFound nine papers.",
    }, .details_json =
        \\{"agents":[{"agent":"scout","id":"subagent-1","title":"Survey","state":"done","background":true,"ms":5000}]}
    },
        \\✓ 1 agent finished
        \\  └ ✓ scout #1  Survey · 5s
        \\    Found nine papers.
    );
    try expectRow(.{ .name = "bg_wait", .args_json = "{}", .width = 60, .result = .{ .output = "Wait window elapsed" }, .details_json =
        \\{"agents":[{"agent":"scout","id":"subagent-1","title":"Survey","state":"running","background":true,"ms":5000}],"gave_up":true}
    },
        \\● 1 still working
        \\  └ ● scout #1  Survey · still working · 5s
    );
}

test "a workflow shows its phases, its agents and how the result starts" {
    const call = "{\"script\":\"return 1\"}";
    try expectRow(.{ .name = "workflow", .args_json = call, .width = 60 }, "\u{25cf} Workflow");
    const working =
        \\{"workflow":{"id":"workflow-1","name":"review_changes","description":"Review the diff, then check it","state":"running","phases":["Review","Check"],"phase":0,
        \\"agents":[{"phase":0,"stat":{"agent":"agent","title":"bugs","state":"done","tools":12,"tokens":20100,"ms":62000}},{"phase":0,"stat":{"title":"speed","state":"running","tools":3,"ms":9000}}],"ms":70000},"results":[]}
    ;
    try expectRow(.{ .name = "workflow", .args_json = call, .details_json = working, .live = true, .width = 74 },
        \\● Workflow review_changes  Review the diff, then check it
        \\  Review
        \\    ✓ bugs · 12 tools · 20.1k tokens · 1m02s
        \\    ● speed
        \\  Check
    );
    const done =
        \\{"workflow":{"id":"workflow-1","name":"review_changes","state":"done","phases":["Check"],"phase":0,
        \\"agents":[{"stat":{"title":"look around","state":"timed_out","ms":1800000}},{"phase":0,"stat":{"title":"check","state":"done","tools":1,"tokens":9800,"ms":21000}}],"ms":1885000}}
    ;
    const said = "Workflow \"review_changes\" finished (2 agents, 31m25s).\n\nTwo problems:\n1. one\n2. two";
    try expectRow(.{ .name = "workflow", .args_json = call, .details_json = done, .result = .{ .output = said }, .width = 74 },
        \\✓ Workflow review_changes
        \\  ✗ look around · Timed out · 30m00s
        \\  Check
        \\    ✓ check · 1 tool · 9.8k tokens · 21s
        \\  Done · 2 agents · 9.8k tokens · 31m25s
        \\    Two problems:
        \\    1. one
        \\    2. two
    );
    // A wait for a workflow is the same row, and a refusal is its reason.
    try expectRow(.{ .name = "bg_wait", .args_json = "{\"id\":\"workflow-1\"}", .details_json = done, .result = .{ .output = "x\n\nFine." }, .width = 40 },
        \\✓ Workflow review_changes
        \\  ✗ look around · Timed out · 30m00s
        \\  Check
        \\    ✓ check · 1 tool · 9.8k tokens · 21s
        \\  Done · 2 agents · 9.8k tokens · 31m25s
        \\    Fine.
    );
    // The result of Pi's package has no record of pz's, and it is over.
    try expectRow(.{ .name = "workflow", .args_json = "{}", .result = .{ .output = "All good." }, .width = 60 },
        \\✓ Workflow
        \\    All good.
    );
    const waited =
        \\{"agents":[],"workflows":[{"id":"workflow-1","name":"review","state":"done","agents":3},{"id":"workflow-2","name":"long","state":"running","agents":1}],"results":[],"gave_up":true}
    ;
    try expectRow(.{ .name = "bg_wait", .args_json = "{\"all\":true}", .details_json = waited, .result = .{ .output = "x" }, .width = 60 },
        \\● 1 workflow finished · 1 still working
        \\  ├ ✓ Workflow review · done · 3 agents
        \\  └ ● Workflow long · still working · 1 agent
    );
    try expectRow(.{ .name = "workflow", .args_json = "{}", .result = .{ .output = "workflow: the script is empty", .is_err = true }, .width = 60 },
        \\✗ Workflow
        \\    workflow: the script is empty
    );
}

test "a workflow row reads as its tasks, not as JSON" {
    try expectRow(.{ .name = "hub_supervisor_submit", .width = 60, .args_json =
        \\{"objective":"Finish the worktree core","tasks":["Write the code",{"id":"verify","task":"Run the tests"}]}
    },
        \\● Start workflow  Finish the worktree core
        \\  ├ ○ Write the code
        \\  └ ○ verify  Run the tests
    );
    const status =
        \\{"run_id":"sv-1","state":"running","objective":"Finish the worktree core","total":4,"accepted":2,"pending":1,"running":1,"failed":0,
        \\"active_tasks":[{"id":"issue","state":"running","task_kind":"implement","assigned_model":"qwen4-35b-a3b"},{"id":"verify","state":"pending","task_kind":"test","assigned_model":null}]}
    ;
    try expectRow(.{ .name = "mcp__hub__supervisor_status", .args_json = "{\"run_id\":\"sv-1\"}", .result = .{ .output = status }, .details_json = "{}", .width = 90 },
        \\● Workflow  Finish the worktree core
        \\  ━━━━━━━━━━━━────  2 of 4 done · 2 accepted · 1 running · 1 waiting
        \\  ├ ● issue · implement · qwen4-35b-a3b
        \\  └ ○ verify · test
    );
    try expectRow(.{ .name = "hub_supervisor_results", .args_json = "{\"run_id\":\"sv-1\"}", .width = 90, .result = .{ .output = "see details" }, .details_json =
        \\{"run_id":"sv-1","total":1,"tasks":[{"id":"issue","task":"PZZ-24: Finish it\nmore","state":"failed","turns":15,"tokens_in":403444,"tokens_out":4666,"attempts":2,"current_model":"m4"}]}
    },
        \\✓ Workflow results  sv-1
        \\  └ ✗ issue  PZZ-24: Finish it · failed · m4 · 15 turns · 408.1k tokens · attempt 2
    );
    // Counters over every session have no whole to draw a bar of.
    try expectRow(.{ .name = "hub_subagent_status", .args_json = "{}", .width = 60, .result = .{ .output = "{\"total\":43784,\"done\":41206,\"running\":21,\"tasks\":[]}" } },
        \\✓ Hub agents
        \\  41206 done · 21 running
    );
    // An answer in another shape is shown as it came, and so is an error.
    try expectRow(.{ .name = "hub_supervisor_cancel", .args_json = "{\"run_id\":\"sv-1\"}", .width = 60, .result = .{ .output = "cancel requested" } },
        \\✓ Cancel workflow  sv-1
        \\    cancel requested
    );
    try expectRow(.{ .name = "hub_subagent_batch", .args_json = "{\"tasks\":[\"a\"]}", .width = 60, .result = .{ .output = "no lane", .is_err = true } },
        \\✗ Start hub agents
        \\    no lane
    );
}

test "a workflow row survives counters no run could have" {
    const biggest = "18446744073709551615";
    for ([_][]const u8{
        "{\"run_id\":\"r\",\"accepted\":1200000000000000000}",
        "{\"run_id\":\"r\",\"done\":" ++ biggest ++ ",\"running\":1,\"failed\":" ++ biggest ++ "}",
        "{\"run_id\":\"r\",\"total\":1,\"done\":5,\"running\":-3,\"failed\":1e300}",
        "{\"run_id\":\"r\",\"total\":" ++ biggest ++ ",\"running\":1,\"tasks\":[{\"id\":\"a\",\"turns\":" ++ biggest ++ ",\"tokens_in\":" ++ biggest ++ ",\"tokens_out\":9}]}",
        "{\"tasks\":[null,7,[],{\"id\":5,\"state\":{}},{\"state\":\"\"}]}",
    }) |answer_json| {
        for ([_]usize{ 0, 24, 80 }) |w| {
            var made = try tool_view.render(testing.allocator, .{ .name = "hub_supervisor_status", .args_json = "{\"tasks\":3}", .result = .{ .output = answer_json }, .width = w });
            made.deinit(testing.allocator);
        }
    }
}

test "what an agent does reads as one short sentence at any length" {
    var buf: [doing_len]u8 = undefined;
    const cases = [_]struct { state: State = .running, tool: []const u8 = "", detail: []const u8 = "", want: []const u8 }{
        .{ .want = "Thinking" },
        .{ .state = .replying, .tool = "read", .want = "Writing the answer" },
        .{ .tool = "read", .detail = "D:\\some\\deep\\project\\src\\modes\\tui\\transcript.zig", .want = "Reading modes\\tui\\transcript.zig" },
        .{ .tool = "bash", .detail = "zig build test", .want = "Running zig build test" },
        .{ .tool = "mcp__github__list_prs", .detail = "open", .want = "github: list_prs open" },
        .{ .tool = "recall", .want = "recall" },
        .{ .tool = "codemode", .detail = "const x = 1;", .want = "Running a script" },
    };
    for (cases) |case| try testing.expectEqualStrings(case.want, doing(&buf, case.state, case.tool, case.detail));
    const long: [200]u8 = @splat('x');
    try testing.expectEqual(@as(usize, 48 + 1 + 200), doing(&buf, .running, long[0..48], &long).len);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_]u64{ 0, 999, 1000, 45_231, 999_949, 999_950, 1_250_000 }) |n| try out.writer.print("{f} ", .{Count{ .n = n }});
    try testing.expectEqualStrings("0 999 1.0k 45.2k 999.9k 1.0M 1.3M ", out.written());
}

test "agent rows survive every width and every failed allocation" {
    const args = Args{ .name = "bg_wait", .args_json = "{\"all\":true}", .result = .{ .output = "a\n\nb\nc" }, .details_json =
        \\{"agents":[{"agent":"\u6d77\u6d77\u6d77","id":"subagent-1","title":"\u6d77\u6d77 wide \u6d77","state":"done","tools":14,"tokens":45231,"ms":72000}]}
    };
    for (0..64) |w| {
        var at = args;
        at.width = w;
        var made = try tool_view.render(testing.allocator, at);
        defer made.deinit(testing.allocator);
        var lines = std.mem.splitScalar(u8, made.text, '\n');
        while (lines.next()) |line| try testing.expect(wc.strwidth(line) <= @max(24, w));
        try testing.expect(std.unicode.utf8ValidateSlice(made.text));
    }
    for (0..200) |fail_at| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        if (tool_view.render(failing.allocator(), args)) |made| {
            var row_made = made;
            row_made.deinit(failing.allocator());
            if (!failing.has_induced_failure) return;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    return error.NeverFinished;
}
