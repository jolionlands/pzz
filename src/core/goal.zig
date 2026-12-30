//! `/goal`: what the person wants in the end, kept with the session. While a
//! goal is active the run starts the next turn by itself when a turn ends,
//! until the model shows that the goal is reached or says what it needs.
//!
//! The model gets no tool for it. It ends a turn with a line `GOAL REACHED: ...`
//! or `GOAL BLOCKED: ...`, as Plan mode reads `[DONE:n]`: the tool list and the
//! prompt cache stay as they are, and a run without a goal hears nothing of it.
//!
//! What ends the turns: Esc, a turn that failed, two turns in a row that used no
//! tool, and `turn_limit` turns. The goal is paused then and `/goal resume` goes
//! on. A goal of a session that is opened again is paused too: opening a session
//! must not start work.
//!
//! Only the thread of the screen touches a `Control`.
const std = @import("std");
const session = @import("session.zig");
const pi_format = @import("session/pi_format.zig");
const short_text = @import("short_text.zig");

const Allocator = std.mem.Allocator;

/// The custom entry of a session that holds the goal. Pi skips entries it does
/// not know.
pub const entry_type = "pz-goal";
/// The custom message that starts a turn for the goal.
pub const message_type = "pz-goal-turn";
pub const max_text = 8 * 1024;
/// Turns until pz asks whether to go on. `/goal resume` gives as many again.
pub const turn_limit = 100;
/// Turns in a row without a tool call until the goal is paused.
const idle_limit = 2;

pub const State = enum { active, paused, blocked, reached };

/// How a turn ended, for the goal.
pub const Turn = struct {
    end: enum { done, failed, stopped } = .done,
    /// Who started it. A watchdog's notice is nobody's answer.
    from: enum { goal, person, notice } = .person,
    tools: u32 = 0,
    ms: u64 = 0,
    /// The end of the last answer, or the reason of a failure.
    text: []const u8 = "",
};

/// What the end of a turn changed, for the chat.
pub const Change = enum { none, reached, blocked, stopped, failed, idle, limit };

/// The saved shape.
const Record = struct {
    state: enum { active, paused, blocked, reached, none } = .none,
    goal: []const u8 = "",
    note: []const u8 = "",
    turns: u32 = 0,
    ms: u64 = 0,
};

pub const Control = struct {
    alloc: Allocator,
    /// Empty without a goal.
    text: []u8 = &.{},
    state: State = .paused,
    /// Why it is paused, what is needed, or what proves it.
    note: short_text.Short(240) = .{},
    turns: u32 = 0,
    /// Where `turns` stood when the goal was set or resumed.
    since: u32 = 0,
    ms: u64 = 0,
    idle: u32 = 0,
    /// The state differs from the saved one.
    unsaved: bool = false,
    /// Saves that failed in a row.
    failures: u32 = 0,

    pub fn deinit(self: *Control) void {
        self.alloc.free(self.text);
        self.* = .{ .alloc = self.alloc };
    }

    pub fn has(self: *const Control) bool {
        return self.text.len != 0;
    }

    /// Whether the next turn is the goal's. `busy` is whether agents of the
    /// session still work: a turn that ended to wait for them is not asked again
    /// before they are done.
    pub fn due(self: *const Control, busy: bool) bool {
        return self.has() and self.state == .active and !(busy and self.idle != 0);
    }

    pub fn firstLine(self: *const Control) []const u8 {
        return self.text[0 .. std.mem.indexOfAny(u8, self.text, "\r\n") orelse self.text.len];
    }

    pub fn set(self: *Control, text: []const u8) error{ OutOfMemory, TooLong }!void {
        const wanted = std.mem.trim(u8, text, " \t\r\n");
        std.debug.assert(wanted.len != 0);
        if (wanted.len > max_text) return error.TooLong;
        const own = try self.alloc.dupe(u8, wanted);
        self.alloc.free(self.text);
        self.* = .{ .alloc = self.alloc, .text = own, .state = .active, .unsaved = true };
    }

    pub fn clear(self: *Control) void {
        self.deinit();
        self.unsaved = true;
    }

    pub fn pause(self: *Control, why: []const u8) void {
        self.state = .paused;
        self.note.set(why);
        self.unsaved = true;
    }

    pub fn goOn(self: *Control) void {
        self.state = .active;
        self.note = .{};
        self.idle = 0;
        self.since = self.turns;
        self.unsaved = true;
    }

    /// Takes the end of a turn in. The next turn is the goal's when it is still
    /// `due` afterwards.
    pub fn finish(self: *Control, turn: Turn) Change {
        if (!self.has()) return .none;
        // An answer to what the goal waits for lets it go on.
        const answered = self.state == .blocked and turn.from == .person and turn.end == .done;
        if (self.state != .active and !answered) return .none;
        self.unsaved = true;
        if (self.turns != 0) self.ms +|= turn.ms;
        if (answered) self.goOn();
        switch (turn.end) {
            .stopped => {
                self.pause("You stopped it.");
                return .stopped;
            },
            .failed => {
                self.pause(turn.text);
                return .failed;
            },
            .done => {},
        }
        // The goal was set while the turn ran: the model has not seen it, and what
        // it says is about another one.
        if (self.turns == 0) return .none;
        if (verdict(turn.text)) |said| {
            self.state = if (said.reached) .reached else .blocked;
            self.note.set(said.why);
            return if (said.reached) .reached else .blocked;
        }
        if (turn.from != .goal) return .none;
        self.idle = if (turn.tools == 0) self.idle + 1 else 0;
        if (self.idle >= idle_limit) {
            self.pause("The last two turns used no tool, so nothing moved.");
            return .idle;
        }
        if (self.turns - self.since >= turn_limit) {
            self.pause(std.fmt.comptimePrint("{d} turns are over.", .{turn_limit}));
            return .limit;
        }
        return .none;
    }

    /// The message of the next turn, owned by the caller. The whole goal goes
    /// into each one: a compaction may have taken the first.
    pub fn nextMessage(self: *Control) Allocator.Error![]u8 {
        std.debug.assert(self.due(false));
        self.turns += 1;
        self.unsaved = true;
        if (self.turns == 1) return std.fmt.allocPrint(self.alloc,
            \\The user set a goal for this session. Work on it until it is reached, over as many turns as it takes.
            \\
            \\<goal>
            \\{s}
            \\</goal>
            \\
            \\- When a turn of yours ends, you are asked to go on, until you end one with a line described below. Nobody answers questions in between: decide what is open and say what you decided.
            \\- Keep the whole goal. Do not make it smaller or call a part of it the goal.
            \\- Before you call it reached, check every part of it with your tools: run it, read it, test it. What you remember or expect is no proof.
            \\- Reached: end your answer with the line `GOAL REACHED: ` and what proves it.
            \\- Only the user can solve it, such as an access, a decision or a missing file: end your answer with the line `GOAL BLOCKED: ` and what you need.
            \\
            \\Start with the first step now.
        , .{self.text});
        return std.fmt.allocPrint(self.alloc,
            \\Go on with the goal. This is turn {d}.
            \\
            \\<goal>
            \\{s}
            \\</goal>
            \\
            \\{s}Look at what is really done, then take the next step with your tools. End your answer with `GOAL REACHED: <what proves it>` only after you checked every part, or with `GOAL BLOCKED: <what you need>` when only the user can solve it.
        , .{ self.turns, self.text, if (self.idle != 0) "Your last turn used no tool, so nothing moved. " else "" });
    }

    // -- the session ---------------------------------------------------------

    /// Saves the goal when it changed. Call it while no turn writes. After an
    /// error it is still unsaved, and the next call tries again.
    pub fn save(self: *Control, store: *session.SessionStore, sid: []const u8, at_ms: i64) !void {
        if (!self.unsaved) return;
        const record: Record = if (!self.has()) .{} else .{
            .state = switch (self.state) {
                .active => .active,
                .paused => .paused,
                .blocked => .blocked,
                .reached => .reached,
            },
            .goal = self.text,
            .note = self.note.text(),
            .turns = self.turns,
            .ms = self.ms,
        };
        const json = try std.json.Stringify.valueAlloc(self.alloc, record, .{});
        defer self.alloc.free(json);
        errdefer self.failures +|= 1;
        try store.append(sid, .{ .at_ms = at_ms, .custom = &.{.{ .custom_type = entry_type, .data_json = json }} });
        self.unsaved = false;
        self.failures = 0;
    }

    /// The goal of the branch that ends at `leaf`, or none. An active one is
    /// paused: it goes on when the person says so.
    pub fn restored(alloc: Allocator, doc: *const pi_format.Session, leaf: ?[]const u8) !Control {
        var out: Control = .{ .alloc = alloc };
        var at = leaf;
        var steps: usize = 0;
        const entry = while (at) |id| : (steps += 1) {
            if (steps > doc.entries.items.len) return error.CyclicParentGraph;
            const entry = doc.findEntry(id) orelse return error.UnknownEntry;
            if (entry.kind == .custom and std.mem.eql(u8, entry.customType() orelse "", entry_type)) break entry;
            at = entry.parentId();
        } else return out;
        const data = entry.field("data") orelse return out;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const raw = try std.json.Stringify.valueAlloc(arena.allocator(), data, .{});
        // A record of a later pz that this one cannot read is no goal.
        const record = std.json.parseFromSliceLeaky(Record, arena.allocator(), raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return out,
        };
        if (record.state == .none or record.goal.len == 0 or record.goal.len > max_text) return out;
        out.text = try alloc.dupe(u8, record.goal);
        out.turns = record.turns;
        out.since = record.turns;
        out.ms = record.ms;
        out.note.set(record.note);
        out.state = switch (record.state) {
            .active, .paused, .none => .paused,
            .blocked => .blocked,
            .reached => .reached,
        };
        return out;
    }

    // -- texts ---------------------------------------------------------------

    /// `/goal` without words.
    pub fn status(self: *const Control, a: Allocator) Allocator.Error![]u8 {
        if (!self.has()) return a.dupe(u8, "No goal is set. `/goal <what you want in the end>` sets one, and pz works on it turn after turn until it is reached.");
        const state = switch (self.state) {
            .active => "Working on it",
            .paused => "Paused",
            .blocked => "Needs you",
            .reached => "Reached",
        };
        const next = switch (self.state) {
            .active => "Esc or /goal pause stops it. /goal clear drops it.",
            .paused => "/goal resume goes on. /goal clear drops it.",
            .blocked => "Answer in the chat and it goes on. /goal clear drops it.",
            .reached => "/goal <text> sets a new one.",
        };
        return std.fmt.allocPrint(a, "Goal: {s}\n{s} \u{b7} {d} turn{s} \u{b7} {f}{s}{s}\n{s}", .{
            self.text, state, self.turns, if (self.turns == 1) "" else "s", Span{ .ms = self.ms }, if (self.note.len != 0) "\n" else "", self.note.text(), next,
        });
    }

    /// The line of the chat for a change, or null when there is nothing to say.
    pub fn news(self: *const Control, a: Allocator, change: Change) Allocator.Error!?[]u8 {
        const head = switch (change) {
            .none => return null,
            .reached => return try std.fmt.allocPrint(a, "\u{2713} Goal reached \u{b7} {d} turn{s} \u{b7} {f}{s}{s}", .{ self.turns, if (self.turns == 1) "" else "s", Span{ .ms = self.ms }, if (self.note.len != 0) "\n" else "", self.note.text() }),
            .blocked => return try std.fmt.allocPrint(a, "\u{25cf} The goal needs you: {s}\nAnswer in the chat and it goes on.", .{self.note.text()}),
            .stopped, .failed, .idle, .limit => "Goal paused",
        };
        return try std.fmt.allocPrint(a, "{s}: {s}\n/goal resume goes on.", .{ head, self.note.text() });
    }
};

/// `45s`, `12m`, `3h05m`.
pub const Span = struct {
    ms: u64,
    pub fn format(self: Span, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = self.ms / 1000;
        if (s < 60) return w.print("{d}s", .{s});
        if (s < 3600) return w.print("{d}m", .{s / 60});
        return w.print("{d}h{d:0>2}m", .{ s / 3600, s % 3600 / 60 });
    }
};

const Verdict = struct { reached: bool, why: []const u8 };

/// The last of the two marks in an answer. It starts a line, or follows the end
/// of a sentence. Models put Markdown and a tick around it. A sentence about the
/// mark ("I will write: GOAL REACHED: ...") is none, and neither is "not yet".
fn verdict(text: []const u8) ?Verdict {
    const dressing = " \t\r*_#>`-";
    var found: ?Verdict = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, "GOAL ")) |at| {
            from = at + "GOAL ".len;
            const before = std.mem.trimEnd(u8, line[0..at], dressing);
            const words = for (before) |c| {
                if (std.ascii.isAlphanumeric(c)) break true;
            } else false;
            if (words and std.mem.indexOfScalar(u8, ".!?)", before[before.len - 1]) == null) continue;
            const reached = std.mem.startsWith(u8, line[from..], "REACHED");
            if (!reached and !std.mem.startsWith(u8, line[from..], "BLOCKED")) continue;
            const rest = std.mem.trimStart(u8, line[from + "REACHED".len ..], "*_` ");
            if (rest.len != 0 and rest[0] != ':') continue;
            const why = undressed(if (rest.len == 0) rest else rest[1..]);
            // The template itself is no verdict.
            if (std.mem.startsWith(u8, why, "<what")) continue;
            if (reached and denies(why)) continue;
            found = .{ .reached = reached, .why = why };
        }
    }
    return found;
}

/// "Not yet, two tests fail" is no proof.
fn denies(why: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(why, "not ")) return true;
    if (!std.ascii.startsWithIgnoreCase(why, "no")) return false;
    return why.len == 2 or std.mem.indexOfScalar(u8, ",.:;!", why[2]) != null;
}

/// A text without the half of a Markdown pair that the cut left at its start or
/// its end. A whole pair in it stays.
fn undressed(text: []const u8) []const u8 {
    var out = std.mem.trim(u8, text, " \t\r");
    for ([_][]const u8{ "**", "`" }) |mark| {
        if (std.mem.count(u8, out, mark) % 2 == 0) continue;
        if (std.mem.endsWith(u8, out, mark)) out = out[0 .. out.len - mark.len] else if (std.mem.startsWith(u8, out, mark)) out = out[mark.len..];
        out = std.mem.trim(u8, out, " \t\r");
    }
    return out;
}

/// The end of the answer that is being written: what comes after the last tool
/// call, as far as a verdict needs it.
pub const Tail = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    tools: u32 = 0,

    pub fn add(self: *Tail, text: []const u8) void {
        const part = text[text.len -| self.buf.len..];
        if (self.len + part.len > self.buf.len) {
            const kept = @min(self.len, self.buf.len - part.len);
            std.mem.copyForwards(u8, self.buf[0..kept], self.buf[self.len - kept .. self.len]);
            self.len = kept;
        }
        @memcpy(self.buf[self.len..][0..part.len], part);
        self.len += part.len;
    }

    pub fn tool(self: *Tail) void {
        self.tools += 1;
        self.len = 0;
    }

    pub fn said(self: *const Tail) []const u8 {
        return self.buf[0..self.len];
    }
};

const testing = std.testing;

test "GOAL a goal goes on until the model shows that it is reached" {
    var goal: Control = .{ .alloc = testing.allocator };
    defer goal.deinit();
    try testing.expect(!goal.due(false));
    try goal.set("  Make the tests green \n");
    const first = try goal.nextMessage();
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "<goal>\nMake the tests green\n</goal>") != null);
    try testing.expectEqual(Change.none, goal.finish(.{ .from = .goal, .tools = 3, .ms = 61_000, .text = "I fixed one. I will end with GOAL REACHED: when all pass." }));
    try testing.expect(goal.due(false));
    const second = try goal.nextMessage();
    defer testing.allocator.free(second);
    try testing.expect(std.mem.startsWith(u8, second, "Go on with the goal. This is turn 2.\n\n<goal>\nMake the tests green\n</goal>"));
    try testing.expectEqual(Change.reached, goal.finish(.{ .from = .goal, .tools = 1, .ms = 1_000, .text = "All run.\n\n**GOAL REACHED:** 12 of 12 tests pass\n" }));
    try testing.expect(!goal.due(false));
    const news = (try goal.news(testing.allocator, .reached)).?;
    defer testing.allocator.free(news);
    try testing.expectEqualStrings("\u{2713} Goal reached \u{b7} 2 turns \u{b7} 1m\n12 of 12 tests pass", news);
}

test "GOAL Esc, a failure, turns without a tool and the limit pause it, and an answer to a block goes on" {
    var goal: Control = .{ .alloc = testing.allocator };
    defer goal.deinit();
    try goal.set("x");
    testing.allocator.free(try goal.nextMessage());
    try testing.expectEqual(Change.stopped, goal.finish(.{ .from = .goal, .end = .stopped }));
    // A paused goal stays paused, whatever is talked about.
    try testing.expectEqual(Change.none, goal.finish(.{ .tools = 2, .text = "GOAL REACHED: no" }));
    try testing.expectEqual(State.paused, goal.state);
    goal.goOn();
    try testing.expectEqual(Change.failed, goal.finish(.{ .from = .goal, .end = .failed, .text = "no lane" }));
    try testing.expectEqualStrings("no lane", goal.note.text());
    goal.goOn();
    try testing.expectEqual(Change.none, goal.finish(.{ .from = .goal, .text = "thinking" }));
    const nudge = try goal.nextMessage();
    defer testing.allocator.free(nudge);
    try testing.expect(std.mem.indexOf(u8, nudge, "Your last turn used no tool") != null);
    try testing.expectEqual(Change.idle, goal.finish(.{ .from = .goal, .text = "still thinking" }));
    goal.goOn();
    try testing.expectEqual(Change.blocked, goal.finish(.{ .from = .goal, .tools = 1, .text = "GOAL BLOCKED: the password of the test server" }));
    try testing.expect(!goal.due(false));
    try testing.expectEqual(Change.none, goal.finish(.{ .text = "Thanks, I have it." }));
    try testing.expect(goal.due(false));
    goal.turns = goal.since + turn_limit;
    try testing.expectEqual(Change.limit, goal.finish(.{ .from = .goal, .tools = 1 }));
    try testing.expect(!goal.due(false));
}

test "GOAL a goal that is set while another one's turn runs is not judged by that turn" {
    var goal: Control = .{ .alloc = testing.allocator };
    defer goal.deinit();
    try goal.set("first");
    testing.allocator.free(try goal.nextMessage());
    try goal.set("second");
    try testing.expectEqual(Change.none, goal.finish(.{ .from = .goal, .tools = 0, .ms = 9_000, .text = "GOAL REACHED: the first one" }));
    try testing.expect(goal.due(false) and goal.idle == 0 and goal.ms == 0);
    // Esc was pressed for the goal that stands there.
    try testing.expectEqual(Change.stopped, goal.finish(.{ .from = .goal, .end = .stopped }));
}

test "GOAL a notice is no answer, and agents that work are waited for" {
    var goal: Control = .{ .alloc = testing.allocator };
    defer goal.deinit();
    try goal.set("x");
    testing.allocator.free(try goal.nextMessage());
    try testing.expectEqual(Change.blocked, goal.finish(.{ .from = .goal, .text = "GOAL BLOCKED: a key" }));
    try testing.expectEqual(Change.none, goal.finish(.{ .from = .notice, .text = "seen" }));
    try testing.expectEqual(State.blocked, goal.state);
    try testing.expectEqual(Change.none, goal.finish(.{ .text = "here it is" }));
    try testing.expect(goal.due(true));
    // The turn started agents and ended to wait for them.
    try testing.expectEqual(Change.none, goal.finish(.{ .from = .goal, .text = "They work." }));
    try testing.expect(!goal.due(true) and goal.due(false));
}

test "GOAL a save that fails leaves the goal unsaved, and the next one takes it" {
    const Flaky = struct {
        store: session.SessionStore = .{ .vt = &.{ .append = append, .replay = undefined, .deinit = undefined } },
        busy: bool = true,
        saved: usize = 0,

        fn append(store: *session.SessionStore, _: []const u8, ev: session.Event) anyerror!void {
            const self: *@This() = @fieldParentPtr("store", store);
            if (self.busy) return error.SessionBusy;
            try testing.expectEqualStrings(entry_type, ev.custom.?[0].custom_type);
            try testing.expectEqualStrings("{\"state\":\"active\",\"goal\":\"x\",\"note\":\"\",\"turns\":0,\"ms\":0}", ev.custom.?[0].data_json);
            self.saved += 1;
        }
    };
    var goal: Control = .{ .alloc = testing.allocator };
    defer goal.deinit();
    try goal.set("x");
    var flaky: Flaky = .{};
    for (1..3) |n| {
        try testing.expectError(error.SessionBusy, goal.save(&flaky.store, "s", 1));
        try testing.expect(goal.unsaved and goal.failures == n);
    }
    flaky.busy = false;
    try goal.save(&flaky.store, "s", 1);
    // Nothing changed, so nothing is written.
    try goal.save(&flaky.store, "s", 1);
    try testing.expect(!goal.unsaved and goal.failures == 0 and flaky.saved == 1);
}

test "GOAL a session keeps the goal of its branch, and an opened one waits" {
    const alloc = testing.allocator;
    const text =
        \\{"type":"session","version":3,"id":"s","timestamp":"2026-12-30T00:00:00.000Z","cwd":"/w"}
        \\{"type":"custom","id":"a1","parentId":null,"timestamp":"2026-12-30T00:00:01.000Z","customType":"pz-goal","data":{"state":"active","goal":"first","note":"","turns":3,"ms":65000}}
        \\{"type":"custom","id":"b1","parentId":"a1","timestamp":"2026-12-30T00:00:02.000Z","customType":"pz-goal","data":{"state":"none","goal":"","note":"","turns":0,"ms":0}}
        \\{"type":"custom","id":"c1","parentId":"a1","timestamp":"2026-12-30T00:00:03.000Z","customType":"pz-goal","data":{"state":"blocked","goal":"second","note":"a key","turns":4,"ms":1,"later":[1]}}
        \\{"type":"custom","id":"d1","parentId":"c1","timestamp":"2026-12-30T00:00:04.000Z","customType":"pz-goal","data":{"state":"dreaming","goal":"third"}}
        \\
    ;
    var doc = try pi_format.parseSession(alloc, text);
    defer doc.deinit();
    const Case = struct { leaf: ?[]const u8, goal: []const u8, state: State = .paused };
    for ([_]Case{ .{ .leaf = "a1", .goal = "first" }, .{ .leaf = "b1", .goal = "" }, .{ .leaf = "c1", .goal = "second", .state = .blocked }, .{ .leaf = "d1", .goal = "" }, .{ .leaf = null, .goal = "" } }) |case| {
        var goal = try Control.restored(alloc, &doc, case.leaf);
        defer goal.deinit();
        try testing.expectEqualStrings(case.goal, goal.text);
        try testing.expectEqual(case.state, goal.state);
        try testing.expect(!goal.due(false) and !goal.unsaved);
    }
    try testing.expectError(error.UnknownEntry, Control.restored(alloc, &doc, "zz"));
}

test "GOAL the marks are read with Markdown around them, and the template is none" {
    for ([_][]const u8{ "GOAL REACHED", "> GOAL REACHED: ok", "### GOAL REACHED: ok", "`GOAL REACHED: ok`", "**GOAL REACHED**: ok", "All checked. GOAL REACHED: ok", "Done! **GOAL REACHED:** ok", "\u{2705} GOAL REACHED: ok", "GOAL REACHED: no failing test is left", "GOAL BLOCKED: a\nGOAL REACHED: ok" }) |text|
        try testing.expect(verdict(text).?.reached);
    for ([_][2][]const u8{
        .{ "- GOAL BLOCKED: a key  ", "a key" },
        .{ "GOAL REACHED: `zig build test` says **12 of 12**", "`zig build test` says **12 of 12**" },
        .{ "`GOAL REACHED: all pass`", "all pass" },
        .{ "**GOAL REACHED: `a` and `b` pass**", "`a` and `b` pass" },
        .{ "**GOAL REACHED:** done", "done" },
    }) |case| try testing.expectEqualStrings(case[1], verdict(case[0]).?.why);
    for ([_][]const u8{ "", "goal reached: small letters", "The GOAL REACHED: line", "I will end with GOAL REACHED: when all pass.", "When all pass I will write: GOAL REACHED: all green", "GOAL REACHED: not yet, two tests fail", "GOAL REACHED: No, one is red", "GOAL REACHEDX", "`GOAL REACHED: <what proves it>`", "GOAL REACHED soon" }) |text|
        try testing.expect(verdict(text) == null);
}

test "GOAL the tail keeps the end of a long answer and forgets what stood before a tool" {
    var tail: Tail = .{};
    tail.add("GOAL REACHED: too early");
    tail.tool();
    try testing.expectEqual(@as(usize, 0), tail.said().len);
    for (0..3000) |_| tail.add("abc");
    tail.add("\nGOAL REACHED: end");
    try testing.expectEqual(@as(usize, 4096), tail.said().len);
    try testing.expectEqualStrings("end", verdict(tail.said()).?.why);
    const long: [5000]u8 = @splat('z');
    tail.add(&long);
    try testing.expectEqual(@as(usize, 4096), tail.said().len);
    try testing.expectEqual(@as(u32, 1), tail.tools);
}
