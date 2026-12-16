//! At most three job summaries above the editor. Names and models are
//! immutable for the lifetime of Run. Never copy prompts or output here.
const std = @import("std");
const iog = @import("iog");
const agents = @import("../../core/subagents.zig");
const ui = @import("subagents_ui.zig");

const max_rows = 3;
const recent_ms = 10_000;

const State = enum {
    running,
    replying,
    finishing,
    stopping,
    done,
    failed,
    timed_out,
    canceled,

    fn label(self: State) []const u8 {
        return if (self == .timed_out) "timed out" else @tagName(self);
    }

    fn tone(self: State) ui.Tone {
        return switch (self) {
            .running, .replying, .finishing => .accent,
            .stopping, .canceled => .warning,
            .done => .success,
            .failed, .timed_out => .err,
        };
    }
};

const Row = struct {
    state: State = .running,
    name: []const u8 = "",
    id: []const u8 = "",
    model: []const u8 = "",
    background: bool = false,
    elapsed_s: u64 = 0,
    left_s: u64 = 0,
    ended_ms: i64 = 0,

    fn draw(self: Row, frame: *ui.Frame, y: usize) !void {
        const w = frame.w;
        const live = self.state == .running or self.state == .replying or self.state == .finishing;
        const tone: ui.Tone = if (live and self.left_s <= 30) .warning else self.state.tone();
        const status = ui.style(tone);
        const dim = ui.style(.dim);
        var x: usize = 1;
        x += try ui.put(frame, x, y, w, self.state.label(), status);
        x = @max(x + 1, 10);
        var buf: [96]u8 = undefined;
        const elapsed = ui.Duration{ .seconds = self.elapsed_s };
        const remaining = ui.Duration{ .seconds = self.left_s };
        const clock = if (live and w >= 48)
            try std.fmt.bufPrint(&buf, "{f}  {f} left", .{ elapsed, remaining })
        else if (live and self.left_s <= 30)
            try std.fmt.bufPrint(&buf, "{f} left", .{remaining})
        else
            try std.fmt.bufPrint(&buf, "{f}", .{elapsed});
        const number = if (std.mem.startsWith(u8, self.id, "subagent-")) self.id["subagent-".len..] else self.id;
        // During the last 30 seconds prefer the ID and the countdown
        // to a mode tag that would push the name off a narrow screen.
        const gap = if (live and self.left_s <= 30 and w < 32) " " else if (self.background) " BG  " else " FG  ";
        const end = w -| (clock.len + gap.len);
        const show_id = number.len > 0 and end >= x + 6 + 2 + number.len;
        const name_end = @min(x + 24, if (show_id) end - (number.len + 2) else end);
        x += try ui.put(frame, x, y, name_end, self.name, ui.style(.bold));
        if (show_id) {
            x += try ui.put(frame, x, y, end, " #", dim);
            x += try ui.put(frame, x, y, end, number, dim);
        }
        x += try ui.put(frame, x, y, w, gap, dim);
        x += try ui.put(frame, x, y, w, clock, if (tone == .warning) status else dim);
        if (self.model.len > 0) _ = try ui.put(frame, x + 2, y, w, self.model, dim);
    }
};

pub const Activity = struct {
    key: []const u8 = "F6",
    stop_key: ?[]const u8 = null,
    rows: [max_rows]Row = @splat(.{}),
    count: usize = 0,
    running: usize = 0,
    done: usize = 0,
    failed: usize = 0,
    timed_out: usize = 0,
    canceled: usize = 0,

    pub fn capture(run: *agents.Run, now: i64, key: []const u8) Activity {
        var result = Activity{ .key = key };
        run.mu.lockUncancelable(iog.get());
        defer run.mu.unlock(iog.get());
        for (run.jobs.items) |job| result.add(job, now);
        return result;
    }

    pub fn add(self: *Activity, job: *const agents.Job, now: i64) void {
        const phase = job.getState();
        const finished = phase.terminal();
        const ended = if (finished) job.ended_ms orelse job.started_ms else now;
        if (finished and (now < ended or now - ended >= recent_ms)) return;
        const state: State = switch (phase) {
            .running => if (job.stop_requested.load(.acquire)) .stopping else if (job.steer_closed.load(.acquire)) .finishing else if (job.replying.load(.acquire)) .replying else .running,
            .done => .done,
            .err => if (job.timed_out) .timed_out else .failed,
            .canceled => .canceled,
        };
        var at = self.running;
        switch (state) {
            .running, .replying, .finishing, .stopping => self.running += 1,
            .done => self.done += 1,
            .failed => self.failed += 1,
            .timed_out => self.timed_out += 1,
            .canceled => self.canceled += 1,
        }
        // Active jobs first, then the most recently settled jobs.
        if (finished) {
            while (at < self.count and self.rows[at].ended_ms > ended) at += 1;
        }
        if (at >= max_rows) return;
        self.count = @min(self.count + 1, max_rows);
        var i = self.count - 1;
        while (i > at) : (i -= 1) self.rows[i] = self.rows[i - 1];
        const elapsed = @max(0, ended - job.started_ms);
        self.rows[at] = .{
            .state = state,
            .name = job.agent_id,
            .id = job.id,
            .model = job.model orelse "",
            .background = job.isBackground(),
            .elapsed_s = @intCast(@divFloor(elapsed, 1000)),
            .left_s = if (finished) 0 else @intCast(@divFloor(@max(0, job.timeout_ms - elapsed) + 999, 1000)),
            .ended_ms = if (finished) ended else 0,
        };
    }

    pub fn height(self: *const Activity, width: usize, room: usize) usize {
        if (width < 28 or self.count == 0 or room < 5) return 0;
        return @min(room - 4, self.count + 1);
    }

    pub fn draw(self: *const Activity, frame: *ui.Frame, y: usize, h: usize) !void {
        if (h == 0) return;
        const w = frame.w;
        const compact = w < 36 and self.stop_key != null and self.key.len != 0;
        var x: usize = if (compact) 0 else 1 + try ui.put(frame, 1, y, w, "Agents", ui.style(.accent_bold));
        if (self.key.len != 0) {
            x += try ui.put(frame, x + 1, y, w, self.key, ui.style(.bold)) + 1;
            if (w >= 36 and (self.stop_key == null or w >= 42)) x += try ui.put(frame, x, y, w, " fleet", ui.style(.dim));
        }
        if (self.stop_key) |key| {
            const gap: usize = if (compact) 1 else 2;
            if (x + gap + key.len + " stop".len <= w) {
                x += try ui.put(frame, x + gap, y, w, key, ui.style(.bold)) + gap;
                x += try ui.put(frame, x, y, w, " stop", ui.style(.dim));
            }
        }
        // A partial count like "1 tim" hides the outcome. Put failures
        // first and summarize the remaining jobs only if the total fits.
        var remaining = self.running + self.timed_out + self.failed + self.canceled + self.done;
        var buf: [48]u8 = undefined;
        for ([_]struct { n: usize, status: State }{
            .{ .n = self.timed_out, .status = .timed_out },
            .{ .n = self.failed, .status = .failed },
            .{ .n = self.running, .status = .running },
            .{ .n = self.canceled, .status = .canceled },
            .{ .n = self.done, .status = .done },
        }) |entry| {
            if (entry.n == 0) continue;
            const gap = if (compact) " " else "  ";
            const text = try std.fmt.bufPrint(&buf, "{s}{d} {s}", .{ gap, entry.n, entry.status.label() });
            if (x + text.len > w) {
                const more = try std.fmt.bufPrint(&buf, "{s}+{d}", .{ gap, remaining });
                if (x + more.len <= w) _ = try ui.put(frame, x, y, w, more, ui.style(.dim));
                break;
            }
            x += try ui.put(frame, x, y, w, text, ui.style(entry.status.tone()));
            remaining -= entry.n;
        }
        for (self.rows[0 .. h - 1], 1..) |row, i| try row.draw(frame, y + i);
    }
};
