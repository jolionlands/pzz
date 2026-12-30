//! The agents of the session, live above the editor:
//!
//!     ⠹ 2 agents running · 1 done                          F6 details  Esc stop
//!     ├ scout #1  Survey the 2026 KV cache papers   12 tools · 45.2k · 1m10s
//!     │   Fetching arxiv.org/html/2612.15818
//!     ├ scout #2  Compare the transform codings      8 tools · 31.0k · 1m08s
//!     │   Writing the answer
//!     └ ✓ reviewer #3  Check the branch                    Done · 88.4k · 4m02s
//!
//! While a workflow runs, the headline is its name, phase and progress:
//!
//!     ⠹ review_changes · Check, 2 of 2 · 3 of 5 agents done
//!
//! A row copies what it shows, so it never borrows from a job. The second line
//! of an agent goes first when the screen is short, then whole agents.
const std = @import("std");
const iog = @import("iog");
const agents = @import("../../core/subagents.zig");
const agent_stat = @import("../../core/agent_stat.zig");
const short_text = @import("../../core/short_text.zig");
const workflow = @import("../../core/workflow.zig");
const view = @import("agent_view.zig");
const spinner = @import("spinner.zig");
const wc = @import("wcwidth.zig");
const ui = @import("subagents_ui.zig");

const State = agent_stat.State;
const max_rows = 5;
/// How long a finished agent stays.
const recent_ms = 10_000;
/// From here on the time that is left matters more than the time spent.
const urgent_s = 60;
const spin_ms = 125;

fn tone(state: State) ui.Tone {
    return switch (state) {
        .running, .replying, .finishing => .accent,
        .stopping, .canceled => .warning,
        .done => .success,
        .failed, .timed_out => .err,
    };
}

const Row = struct {
    state: State = .running,
    name: short_text.Short(40) = .{},
    id: short_text.Short(12) = .{},
    title: short_text.Short(160) = .{},
    tool: short_text.Short(48) = .{},
    detail: short_text.Short(200) = .{},
    tools: u32 = 0,
    tokens: u64 = 0,
    elapsed_s: u64 = 0,
    left_s: u64 = 0,
    ended_ms: i64 = 0,

    fn urgent(self: *const Row) bool {
        return self.state.live() and self.left_s <= urgent_s;
    }

    /// Right of the row: how it ended, what it took, or how long it has left.
    fn spent(self: *const Row, buf: []u8, w: usize) []const u8 {
        var out = std.Io.Writer.fixed(buf);
        self.writeSpent(&out, w) catch {};
        return out.buffered();
    }

    fn writeSpent(self: *const Row, out: *std.Io.Writer, w: usize) !void {
        if (self.urgent()) return out.print("{f} left", .{ui.Duration{ .seconds = self.left_s }});
        if (!self.state.live()) {
            try out.writeAll(view.ended(self.state));
            if (w < 36) return;
            try out.writeAll(" \u{b7} ");
        } else if (w >= 72 and self.tools != 0) {
            try out.print("{d} tool{s} \u{b7} ", .{ self.tools, if (self.tools == 1) "" else "s" });
        }
        if (w >= 56 and self.tokens != 0) try out.print("{f} \u{b7} ", .{view.Count{ .n = self.tokens }});
        try out.print("{f}", .{ui.Duration{ .seconds = self.elapsed_s }});
    }

    fn draw(self: *const Row, frame: *ui.Frame, y: usize, last: bool, two: bool) !void {
        const w = frame.w;
        const dim = ui.style(.dim);
        var x: usize = 1;
        x += try ui.put(frame, x, y, w, if (last) "\u{2514} " else "\u{251c} ", dim);
        const alert = self.urgent() or !self.state.live();
        if (!self.state.live() or self.state == .stopping) {
            x += try ui.put(frame, x, y, w, view.markOf(self.state).glyph, ui.style(tone(self.state)));
            x += 1;
        }
        var buf: [96]u8 = undefined;
        const right = self.spent(&buf, w);
        const right_at = w -| (wc.strwidth(right) + 1);
        const limit = right_at -| 1;
        x += try ui.put(frame, x, y, limit, self.name.text(), ui.style(.bold));
        if (self.id.len != 0 and x + 2 + self.id.len <= limit) {
            x += try ui.put(frame, x, y, limit, " #", dim);
            x += try ui.put(frame, x, y, limit, self.id.text(), dim);
        }
        // One line has room for the task or for what the agent does with it.
        if (self.title.len != 0) _ = try clip(frame, x + 2, y, limit, self.title.text(), ui.style(.text));
        _ = try ui.put(frame, @max(right_at, x + 1), y, w, right, if (alert) ui.style(if (self.urgent()) .warning else tone(self.state)) else dim);
        if (!two) return;
        if (!last) _ = try ui.put(frame, 1, y + 1, w, "\u{2502}", dim);
        var said: [view.doing_len]u8 = undefined;
        _ = try clip(frame, 5, y + 1, w -| 1, view.doing(&said, self.state, self.tool.text(), self.detail.text()), ui.style(.muted));
    }
};

/// Writes `text` before column `limit`, ending in an ellipsis when it is cut.
fn clip(frame: *ui.Frame, x: usize, y: usize, limit: usize, text: []const u8, style: ui.Style) !usize {
    if (x + 3 > limit) return 0;
    if (wc.strwidth(text) <= limit - x) return ui.put(frame, x, y, limit, text, style);
    const kept = std.mem.trimEnd(u8, text[0..ui.prefixFitting(text, limit - x - 1)], " ");
    const n = try ui.put(frame, x, y, limit, kept, style);
    return n + try ui.put(frame, x + n, y, limit, "\u{2026}", style);
}

pub const Activity = struct {
    key: []const u8 = "F6",
    stop_key: ?[]const u8 = null,
    rows: [max_rows]Row = @splat(.{}),
    count: usize = 0,
    /// Agents of each state, the ones without a row included.
    totals: [@typeInfo(State).@"enum".field_names.len]u16 = @splat(0),
    spin: u8 = 0,
    flow: Flow = .{},

    /// The workflow in the headline: the newest one that runs.
    const Flow = struct {
        name: short_text.Short(64) = .{},
        phase: short_text.Short(60) = .{},
        at: u8 = 0,
        of: u8 = 0,
        done: u32 = 0,
        all: u32 = 0,
    };

    pub fn capture(run: *agents.Run, now: i64, key: []const u8) Activity {
        var result = Activity{ .key = key };
        run.mu.lockUncancelable(iog.get());
        defer run.mu.unlock(iog.get());
        for (run.jobs.items) |job| result.add(job, now);
        for (run.flows.items) |flow| result.lead(flow);
        return result;
    }

    pub fn lead(self: *Activity, flow: *workflow.Flow) void {
        if (!flow.getState().live()) return;
        flow.hold();
        defer flow.release();
        self.flow = .{ .name = flow.name, .of = flow.phase_count, .all = @intCast(flow.members.items.len + flow.queued) };
        if (flow.phase != workflow.no_phase) {
            self.flow.phase = flow.phases[flow.phase];
            self.flow.at = flow.phase + 1;
        }
        for (flow.members.items) |member| self.flow.done += @intFromBool(member.job.getState().terminal());
    }

    pub fn add(self: *Activity, job: *agents.Job, now: i64) void {
        var live: agents.Live = undefined;
        const stat = agent_stat.of(job, &live, now);
        const finished = !stat.state.live();
        // The chat entry of a workflow lists the agents that ended.
        if (finished and job.flow != null) return;
        const ended = if (finished) job.ended_ms orelse job.started_ms else now;
        if (finished and (now < ended or now - ended >= recent_ms)) return;
        // Working agents first in the order they started, then the ones that
        // ended last.
        var at = self.running();
        self.totals[@backingInt(stat.state)] +|= 1;
        if (finished) {
            while (at < self.count and self.rows[at].ended_ms > ended) at += 1;
        }
        if (at >= max_rows) return;
        self.count = @min(self.count + 1, max_rows);
        var i = self.count - 1;
        while (i > at) : (i -= 1) self.rows[i] = self.rows[i - 1];
        // An agent of a workflow is known by what the script calls it.
        const own = job.flow != null and stat.title.len != 0;
        self.rows[at] = .{
            .state = stat.state,
            .name = .from(if (own) stat.title else stat.agent),
            .id = .from(view.shortId(stat.id)),
            .title = .from(if (own) "" else stat.title),
            .tool = .from(stat.tool),
            .detail = .from(stat.detail),
            .tools = stat.tools,
            .tokens = stat.tokens,
            .elapsed_s = stat.ms / 1000,
            .left_s = if (finished) 0 else @intCast(@divFloor(@max(0, job.timeout_ms - @as(i64, @intCast(stat.ms))) + 999, 1000)),
            .ended_ms = if (finished) ended else 0,
        };
    }

    /// Moves the spinner while an agent works, so an idle screen stays idle.
    pub fn step(self: *Activity, now: i64) void {
        self.spin = if (self.running() == 0 and self.flow.name.len == 0) 0 else @intCast(@mod(@divFloor(now, spin_ms), spinner.chars.len));
    }

    fn total(self: *const Activity, state: State) usize {
        return self.totals[@backingInt(state)];
    }

    pub fn running(self: *const Activity) usize {
        return self.total(.running) + self.total(.replying) + self.total(.finishing) + self.total(.stopping);
    }

    fn all(self: *const Activity) usize {
        var n: usize = 0;
        for (self.totals) |part| n += part;
        return n;
    }

    /// Rows with a second line: an agent that works says what it does.
    fn speaking(self: *const Activity) usize {
        var n: usize = 0;
        for (self.rows[0..self.count]) |row| n += @intFromBool(row.state.live());
        return n;
    }

    /// The strip never takes more than two fifths of the room for its second
    /// lines and the blank row that sets it off from the chat, and it always
    /// leaves four rows of the chat.
    pub fn height(self: *const Activity, width: usize, room: usize) usize {
        if (width < 28 or room < 5) return 0;
        // A workflow can be between two agents: its headline stays.
        if (self.count == 0) return if (self.flow.name.len != 0) 1 else 0;
        const short = self.count + 1;
        const tall = short + self.speaking() + 1;
        if (width >= 48 and tall <= room * 2 / 5) return tall;
        return @min(room - 4, short);
    }

    pub fn draw(self: *const Activity, frame: *ui.Frame, y: usize, h: usize) !void {
        if (h == 0) return;
        const two = h > self.count + 1;
        const top = if (two) y + 1 else y;
        try self.drawHead(frame, top);
        const shown = if (two) self.count else @min(self.count, h - 1);
        var line = top + 1;
        for (self.rows[0..shown], 1..) |*row, n| {
            const tall = two and row.state.live();
            try row.draw(frame, line, n == shown, tall);
            line += if (tall) 2 else 1;
        }
    }

    const Part = struct { n: usize, said: []const u8, tone: ui.Tone };

    fn drawHead(self: *const Activity, frame: *ui.Frame, y: usize) !void {
        const w = frame.w;
        const busy = self.running();
        const bad = self.total(.failed) + self.total(.timed_out);
        var x: usize = 1;
        var glyph: [4]u8 = undefined;
        const works = busy != 0 or self.flow.name.len != 0;
        const mark = if (works) spinner.utf8(self.spin, &glyph) else if (bad != 0) "\u{2717}" else if (self.total(.canceled) != 0) "\u{25a0}" else "\u{2713}";
        const head: ui.Tone = if (works) .accent else if (bad != 0) .err else if (self.total(.canceled) != 0) .warning else .success;
        x += try ui.put(frame, x, y, w, mark, ui.style(head)) + 1;

        const keys_w = self.keysWidth(w);
        const limit = w -| (keys_w + 1);
        if (self.flow.name.len != 0) {
            try self.drawFlow(frame, x, y, limit);
            return self.drawKeys(frame, w - keys_w, y, w >= 60);
        }
        // Trouble comes first when not every count fits.
        const wide = [_]Part{
            .{ .n = busy, .said = "running", .tone = .accent_bold },
            .{ .n = self.total(.timed_out), .said = "timed out", .tone = .err },
            .{ .n = self.total(.failed), .said = "failed", .tone = .err },
            .{ .n = self.total(.canceled), .said = "stopped", .tone = .warning },
            .{ .n = self.total(.done), .said = "done", .tone = .success },
        };
        const narrow = [_]Part{ wide[1], wide[2], wide[0], wide[3], wide[4] };
        if (x + partsWidth(&wide, true) <= limit) {
            _ = try self.drawParts(frame, x, y, limit, &wide, true);
        } else {
            _ = try self.drawParts(frame, x, y, limit, &narrow, false);
        }
        try self.drawKeys(frame, w - keys_w, y, w >= 60);
    }

    fn drawFlow(self: *const Activity, frame: *ui.Frame, from: usize, y: usize, limit: usize) !void {
        var x = from;
        x += try clip(frame, x, y, limit, self.flow.name.text(), ui.style(.accent_bold));
        var buf: [96]u8 = undefined;
        if (self.flow.phase.len != 0) {
            const text = if (self.flow.of > 1)
                try std.fmt.bufPrint(&buf, " \u{b7} {s}, {d} of {d}", .{ self.flow.phase.text(), self.flow.at, self.flow.of })
            else
                try std.fmt.bufPrint(&buf, " \u{b7} {s}", .{self.flow.phase.text()});
            x += try clip(frame, x, y, limit, text, ui.style(.text));
        }
        if (self.flow.all == 0) return;
        const text = try std.fmt.bufPrint(&buf, " \u{b7} {d} of {d} agent{s} done", .{ self.flow.done, self.flow.all, if (self.flow.all == 1) "" else "s" });
        if (x + wc.strwidth(text) <= limit) _ = try ui.put(frame, x, y, limit, text, ui.style(.dim));
    }

    fn partsWidth(parts: []const Part, noun: bool) usize {
        var n: usize = 0;
        for (parts) |part| {
            if (part.n == 0) continue;
            if (n != 0) n += 3 else if (noun) n += if (part.n == 1) "agent ".len else "agents ".len;
            n += std.fmt.count("{d} {s}", .{ part.n, part.said });
        }
        return n;
    }

    fn drawParts(self: *const Activity, frame: *ui.Frame, from: usize, y: usize, limit: usize, parts: []const Part, noun: bool) !usize {
        var x = from;
        var left = self.all();
        var buf: [48]u8 = undefined;
        for (parts) |part| {
            if (part.n == 0) continue;
            const first = x == from;
            const gap = if (first) "" else " \u{b7} ";
            const text = try std.fmt.bufPrint(&buf, "{d} {s}{s}", .{ part.n, if (!first or !noun) "" else if (part.n == 1) "agent " else "agents ", part.said });
            if (x + wc.strwidth(gap) + text.len > limit) {
                // What does not fit is still counted.
                const more = try std.fmt.bufPrint(&buf, "{s}+{d}", .{ if (first) "" else " ", left });
                if (x + more.len <= limit) x += try ui.put(frame, x, y, limit, more, ui.style(.dim));
                break;
            }
            x += try ui.put(frame, x, y, limit, gap, ui.style(.dim));
            x += try ui.put(frame, x, y, limit, text, ui.style(part.tone));
            left -= part.n;
        }
        return x;
    }

    const open_said = " details";
    const stop_said = " stop";

    /// The keys keep their names on a narrow screen and lose what they do,
    /// except for the one that stops an agent.
    fn keysWidth(self: *const Activity, w: usize) usize {
        var n: usize = 0;
        if (self.key.len != 0) n += self.key.len + if (w >= 60) open_said.len else 0;
        if (self.stop_key) |key| n += key.len + stop_said.len + if (n != 0) @as(usize, if (w >= 60) 2 else 1) else 0;
        return n + 1;
    }

    fn drawKeys(self: *const Activity, frame: *ui.Frame, from: usize, y: usize, wide: bool) !void {
        var x = from;
        const w = frame.w;
        if (self.key.len != 0) {
            x += try ui.put(frame, x, y, w, self.key, ui.style(.bold));
            if (wide) x += try ui.put(frame, x, y, w, open_said, ui.style(.dim));
        }
        if (self.stop_key) |key| {
            if (x != from) x += if (wide) 2 else 1;
            x += try ui.put(frame, x, y, w, key, ui.style(.bold));
            _ = try ui.put(frame, x, y, w, stop_said, ui.style(.dim));
        }
    }
};
