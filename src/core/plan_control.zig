//! Serialized Plan transitions. A publisher commits canonical session entries
//! before a candidate becomes visible to tools or the UI.
const std = @import("std");
const iog = @import("iog");
const plan = @import("plan.zig");
const pi_format = @import("session/pi_format.zig");

pub const Action = enum { enter, normal, execute };
pub const Update = struct {
    plan_ready: bool = false,
    completed: bool = false,
    changed: bool = false,
};

/// Owned selected state. After acceptPrepared, owns the former live state.
/// Accept once, then deinit; discarding before acceptance leaves Control intact.
pub const PreparedRestore = struct {
    state: plan.State,
    found: bool,

    pub fn deinit(self: *PreparedRestore) void {
        self.state.deinit();
    }
};

pub const Control = struct {
    // All access to state, including allocations, is serialized by mutex.
    // Returned states/text own their memory through the init allocator. It must
    // support concurrent frees when callers consume these outputs concurrently.
    state: plan.State,
    mutex: std.Io.Mutex = .init,
    mode_value: std.atomic.Value(u8) = .init(@backingInt(plan.Mode.normal)),

    pub fn init(alloc: std.mem.Allocator) Control {
        return .{ .state = plan.State.init(alloc) };
    }
    pub fn deinit(self: *Control) void {
        // Callers must quiesce other operations before destroying the control.
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        self.state.deinit();
        self.mode_value.store(@backingInt(plan.Mode.normal), .release);
    }
    pub fn snapshot(self: *Control) !plan.State {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        return self.state.clone();
    }
    pub fn mode(self: *const Control) plan.Mode {
        return @fromBackingInt(@intCast(self.mode_value.load(.acquire)));
    }
    pub fn contextText(self: *Control) !?[]u8 {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        return self.state.contextText();
    }
    pub fn statusText(self: *Control) ![]u8 {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        return self.state.statusText();
    }

    /// publisher.save must atomically persist its canonical record(s), and must
    /// not reenter any locking controller method. mode() remains safe to read.
    pub fn change(self: *Control, action: Action, publisher: anytype) !void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        const desired: plan.Mode = switch (action) {
            .enter => .plan,
            .normal => .normal,
            .execute => if (self.state.steps.items.len == 0) .normal else .execute,
        };
        if (self.state.mode == desired and (action == .execute or self.state.steps.items.len == 0)) return;
        var next = try self.state.clone();
        defer next.deinit();
        switch (action) {
            .enter => next.enterPlan(),
            .normal => next.normal(),
            .execute => try next.execute(),
        }
        try self.publish(&next, false, publisher);
    }
    /// Intermediate assistant turn: tool execution may still follow.
    pub fn observeTurn(self: *Control, text: []const u8, publisher: anytype) !Update {
        return self.observe(text, false, publisher);
    }

    pub fn observeAssistant(self: *Control, text: []const u8, publisher: anytype) !Update {
        return self.observe(text, true, publisher);
    }

    fn observe(self: *Control, text: []const u8, final: bool, publisher: anytype) !Update {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        if (self.state.mode == .normal) return .{};
        var next = try self.state.clone();
        defer next.deinit();
        var result: Update = .{};
        switch (next.mode) {
            .normal => return .{},
            .plan => {
                if (!try next.parsePlan(text)) return .{};
                if (sameState(&self.state, &next)) return .{};
                result.plan_ready = true;
            },
            .execute => {
                const progressed = next.applyDone(text);
                if (final and next.allDone()) {
                    // A crash can leave execute/all-completed persisted by Pi
                    // before its final normal record; a fresh DONE is optional.
                    next.normal();
                    result.completed = true;
                } else if (!progressed) return .{};
            },
        }
        try self.publish(&next, result.completed, publisher);
        result.changed = true;
        return result;
    }

    /// The immutable session must remain alive for the call. An explicit null
    /// leaf selects the root; it never means the last entry in the document.
    /// Malformed selected data/ancestry leaves the prior controller untouched.
    pub fn prepareSelected(self: *Control, session: *const pi_format.Session, leaf: ?[]const u8) !PreparedRestore {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        var next = plan.State.init(self.state.alloc);
        errdefer next.deinit();
        var current = leaf;
        var newest: ?*const pi_format.Entry = null;
        var visited: usize = 0;
        while (current) |id| {
            const entry = session.findEntry(id) orelse {
                return if (visited == 0) error.UnknownEntry else error.MissingParent;
            };
            if (visited >= session.entries.items.len) return error.CyclicParentGraph;
            if (newest == null and entry.kind == .custom and
                std.mem.eql(u8, entry.customType() orelse "", "pi-plan")) newest = entry;
            visited += 1;
            current = entry.parentId();
        }
        if (newest) |entry| {
            const data = entry.field("data") orelse return error.InvalidPlan;
            const raw = try std.json.Stringify.valueAlloc(self.state.alloc, data, .{});
            defer self.state.alloc.free(raw);
            try next.restoreJson(raw);
        }
        return .{ .state = next, .found = newest != null };
    }

    /// Publish only after canonical history commits. No allocation or failure.
    /// The caller retains ownership of prepared and must deinit it afterward.
    pub fn acceptPrepared(self: *Control, prepared: *PreparedRestore) void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        self.commit(&prepared.state);
    }

    pub fn restoreSelected(self: *Control, session: *const pi_format.Session, leaf: ?[]const u8) !bool {
        var prepared = try self.prepareSelected(session, leaf);
        defer prepared.deinit();
        self.acceptPrepared(&prepared);
        return prepared.found;
    }

    fn publish(self: *Control, next: *plan.State, complete: bool, publisher: anytype) !void {
        const json = try next.dataJson();
        defer next.alloc.free(json);
        try publisher.save(json, complete);
        // Nothing after persistence may allocate or fail.
        self.commit(next);
    }

    fn commit(self: *Control, next: *plan.State) void {
        std.mem.swap(plan.State, &self.state, next);
        self.mode_value.store(@backingInt(self.state.mode), .release);
    }
};

fn sameState(a: *const plan.State, b: *const plan.State) bool {
    if (a.mode != b.mode or a.steps.items.len != b.steps.items.len) return false;
    for (a.steps.items, b.steps.items) |first, second| {
        if (first.step != second.step or first.completed != second.completed or
            !std.mem.eql(u8, first.text, second.text)) return false;
    }
    return true;
}

const ohsnap = @import("ohsnap"){};

const TestPublisher = struct {
    const Record = struct { json: []u8, complete: bool };
    alloc: std.mem.Allocator,
    records: std.ArrayList(Record) = .empty,
    attempts: usize = 0,
    fail: bool = false,
    control: ?*const Control = null,
    expected_mode: ?plan.Mode = null,

    fn deinit(self: *TestPublisher) void {
        for (self.records.items) |record| self.alloc.free(record.json);
        self.records.deinit(self.alloc);
    }
    pub fn save(self: *TestPublisher, json: []const u8, complete: bool) !void {
        self.attempts += 1;
        if (self.expected_mode) |expected| try std.testing.expectEqual(expected, self.control.?.mode());
        if (self.fail) return error.PersistenceFailed;
        const copy = try self.alloc.dupe(u8, json);
        errdefer self.alloc.free(copy);
        try self.records.append(self.alloc, .{ .json = copy, .complete = complete });
    }
};

const TestNoopPublisher = struct {
    pub fn save(_: @This(), _: []const u8, _: bool) !void {}
};

fn testData(control: *Control) ![]u8 {
    var state = try control.snapshot();
    defer state.deinit();
    return state.dataJson();
}

const test_plan = "Plan:\n1. inspect the engine\n2. verify the runtime";

test "plan control retains completed progress until the agent finishes tools" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    var publisher = TestPublisher{ .alloc = std.testing.allocator };
    defer publisher.deinit();
    try control.change(.enter, &publisher);
    _ = try control.observeAssistant(test_plan, &publisher);
    try control.change(.execute, &publisher);
    const turn = try control.observeTurn("[DONE:1] [DONE:2]", &publisher);
    try std.testing.expect(turn.changed and !turn.completed);
    try std.testing.expectEqual(plan.Mode.execute, control.mode());
    var state = try control.snapshot();
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 2), state.completedCount());
    try std.testing.expect(!publisher.records.items[publisher.records.items.len - 1].complete);
    const final = try control.observeAssistant("Final verification finished.", &publisher);
    try std.testing.expect(final.completed);
    try std.testing.expectEqual(plan.Mode.normal, control.mode());
    try std.testing.expect(publisher.records.items[publisher.records.items.len - 1].complete);
}
const test_session =
    \\{"type":"session","version":3,"id":"plan-test","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/work"}
    \\{"type":"message","id":"u1","parentId":null,"message":{"role":"user","content":"start"}}
    \\{"type":"custom","id":"pa","parentId":"u1","customType":"pi-plan","data":{"mode":"plan","steps":[{"step":1,"text":"Branch A plan","completed":false}],"future":{"retain":true}}}
    \\{"type":"custom","id":"ea","parentId":"pa","customType":"pi-plan","data":{"mode":"execute","steps":[{"step":1,"text":"Branch A plan","completed":true},{"step":2,"text":"Branch A verify","completed":false}]}}
    \\{"type":"message","id":"a1","parentId":"ea","message":{"role":"assistant","content":"older turn"}}
    \\{"type":"message","id":"u2","parentId":"a1","message":{"role":"user","content":"keep this turn"}}
    \\{"type":"compaction","id":"ca","parentId":"u2","summary":"compacted","firstKeptEntryId":"u2"}
    \\{"type":"custom_message","id":"ma","parentId":"ca","customType":"pi-plan-context","content":"transient context","display":false}
    \\{"type":"custom","id":"pb","parentId":"u1","customType":"pi-plan","data":{"mode":"plan","steps":[{"step":9,"text":"Branch B task","completed":false}]}}
    \\{"type":"custom","id":"nb","parentId":"pb","customType":"pi-plan","data":{"mode":"normal","steps":[]}}
    \\{"type":"custom","id":"broken","parentId":"pa","customType":"pi-plan","data":{"mode":"execute","steps":[{"step":0,"text":"invalid ID","completed":false}]}}
    \\{"type":"custom","id":"missing-data","parentId":"pa","customType":"pi-plan"}
    \\{"type":"custom_message","id":"display-only","parentId":"u1","customType":"pi-plan","content":"not persisted state","display":true}
    \\{"type":"custom","id":"complete-execute","parentId":"pb","customType":"pi-plan","data":{"mode":"execute","steps":[{"step":9,"text":"Branch B task","completed":true}]}}
++ "\n";

test "plan control publishes transitions before exposing their mode" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    var publisher = TestPublisher{ .alloc = std.testing.allocator, .control = &control, .expected_mode = .normal };
    defer publisher.deinit();
    try control.change(.enter, &publisher);
    try std.testing.expectEqual(plan.Mode.plan, control.mode());
    try std.testing.expectEqual(@as(usize, 1), publisher.records.items.len);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "{"mode":"plan","steps":[]}"
    ).expectEqual(publisher.records.items[0].json);
    try std.testing.expect(!publisher.records.items[0].complete);
    publisher.expected_mode = .plan;
    const update = try control.observeAssistant(test_plan, &publisher);
    try std.testing.expect(update.plan_ready and update.changed and !update.completed);
    try control.change(.execute, &publisher);
    try std.testing.expectEqual(plan.Mode.execute, control.mode());
    publisher.expected_mode = .execute;
    try control.change(.normal, &publisher);
    try std.testing.expectEqual(plan.Mode.normal, control.mode());
    try std.testing.expectEqual(@as(usize, 4), publisher.records.items.len);
}

test "plan control progress persists partial state and atomically completes the plan" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    var publisher = TestPublisher{ .alloc = std.testing.allocator };
    defer publisher.deinit();
    try control.change(.enter, &publisher);
    _ = try control.observeAssistant(test_plan, &publisher);
    try control.change(.execute, &publisher);
    const partial = try control.observeAssistant("[DONE:1] [DONE:9] [DONE:1]", &publisher);
    try std.testing.expect(partial.changed and !partial.completed and !partial.plan_ready);
    const data = try testData(&control);
    defer std.testing.allocator.free(data);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "{"mode":"execute","steps":[{"step":1,"text":"Inspect the engine","completed":true},{"step":2,"text":"Verify the runtime","completed":false}]}"
    ).expectEqual(data);
    const complete = try control.observeAssistant("finished [done:2]", &publisher);
    try std.testing.expect(complete.completed and complete.changed and !complete.plan_ready);
    try std.testing.expectEqual(plan.Mode.normal, control.mode());
    try std.testing.expectEqual(@as(usize, 5), publisher.records.items.len);
    try std.testing.expect(publisher.records.items[4].complete);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "{"mode":"normal","steps":[]}"
    ).expectEqual(publisher.records.items[4].json);
    var state = try control.snapshot();
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 0), state.steps.items.len);
}

test "plan control ignores identical lists and non-progress assistant text" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    var publisher = TestPublisher{ .alloc = std.testing.allocator };
    defer publisher.deinit();
    try control.change(.normal, &publisher);
    try std.testing.expect(!(try control.observeAssistant(test_plan, &publisher)).changed);
    try control.change(.enter, &publisher);
    try control.change(.enter, &publisher);
    try std.testing.expect(!(try control.observeAssistant("No Plan header [DONE:1]", &publisher)).changed);
    _ = try control.observeAssistant(test_plan, &publisher);
    try std.testing.expect(!(try control.observeAssistant(test_plan, &publisher)).changed);
    try control.change(.execute, &publisher);
    try control.change(.execute, &publisher);
    try std.testing.expect(!(try control.observeAssistant("[DONE:99] [DONE:-1]", &publisher)).changed);
    try std.testing.expectEqual(@as(usize, 3), publisher.attempts);
    try std.testing.expectEqual(plan.Mode.execute, control.mode());
}

test "plan control executes an empty plan by publishing normal mode" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    var publisher = TestPublisher{ .alloc = std.testing.allocator };
    defer publisher.deinit();
    try control.change(.enter, &publisher);
    try control.change(.execute, &publisher);
    try std.testing.expectEqual(plan.Mode.normal, control.mode());
    try std.testing.expectEqual(@as(usize, 2), publisher.records.items.len);
    try std.testing.expect(!publisher.records.items[1].complete);
}

test "plan control failed publication leaves parsed execute and completion state unchanged" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    var publisher = TestPublisher{ .alloc = std.testing.allocator };
    defer publisher.deinit();
    try control.change(.enter, &publisher);
    publisher.fail = true;
    try std.testing.expectError(error.PersistenceFailed, control.observeAssistant(test_plan, &publisher));
    try testRawState(&control, .empty_plan);
    publisher.fail = false;
    _ = try control.observeAssistant(test_plan, &publisher);
    publisher.fail = true;
    try std.testing.expectError(error.PersistenceFailed, control.change(.execute, &publisher));
    try testRawState(&control, .ready_plan);
    publisher.fail = false;
    try control.change(.execute, &publisher);
    publisher.fail = true;
    try std.testing.expectError(error.PersistenceFailed, control.observeAssistant("[DONE:1]", &publisher));
    try testRawState(&control, .execute_plan);
    publisher.fail = false;
    _ = try control.observeAssistant("[DONE:1]", &publisher);
    publisher.fail = true;
    try std.testing.expectError(error.PersistenceFailed, control.observeAssistant("[DONE:2]", &publisher));
    try testRawState(&control, .partial_plan);
    try std.testing.expectEqual(@as(usize, 4), publisher.records.items.len);
}

test "plan control restores selected branches through full precompaction ancestry" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try std.testing.expect(try control.restoreSelected(&session, "ma"));
    const a = try testData(&control);
    defer std.testing.allocator.free(a);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "{"mode":"execute","steps":[{"step":1,"text":"Branch A plan","completed":true},{"step":2,"text":"Branch A verify","completed":false}]}"
    ).expectEqual(a);
    try std.testing.expectEqual(plan.Mode.execute, control.mode());
    try std.testing.expect(try control.restoreSelected(&session, "pb"));
    const b = try testData(&control);
    defer std.testing.allocator.free(b);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "{"mode":"plan","steps":[{"step":9,"text":"Branch B task","completed":false}]}"
    ).expectEqual(b);
    try std.testing.expect(try control.restoreSelected(&session, "pa"));
    const retained = session.findEntry("pa").?.field("data").?.object.get("future").?.object.get("retain").?.bool;
    try std.testing.expect(retained);
}

test "plan control explicit root and no-plan ancestry reset without guessing a later branch" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try std.testing.expect(try control.restoreSelected(&session, "pa"));
    try std.testing.expect(!(try control.restoreSelected(&session, null)));
    try testRawState(&control, .normal);
    try std.testing.expect(try control.restoreSelected(&session, "ea"));
    try std.testing.expect(!(try control.restoreSelected(&session, "display-only")));
    try testRawState(&control, .normal);
    try std.testing.expect(try control.restoreSelected(&session, "nb"));
    try testRawState(&control, .normal);
}

test "plan control malformed newest record and missing selected leaf preserve previous state" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    for ([_][]const u8{ "broken", "missing-data" }) |leaf| {
        try std.testing.expectError(error.InvalidPlan, control.restoreSelected(&session, leaf));
        try testRawState(&control, .ready_plan);
    }
    try std.testing.expectError(error.UnknownEntry, control.restoreSelected(&session, "absent"));
    try testRawState(&control, .ready_plan);
}

test "plan control completes a restored crash intermediate without a new DONE tag" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try std.testing.expect(try control.restoreSelected(&session, "complete-execute"));
    try std.testing.expectEqual(plan.Mode.execute, control.mode());
    var publisher = TestPublisher{ .alloc = std.testing.allocator, .fail = true };
    defer publisher.deinit();
    try std.testing.expectError(error.PersistenceFailed, control.observeAssistant("continue", &publisher));
    try std.testing.expectEqual(plan.Mode.execute, control.mode());
    var saved = try control.snapshot();
    defer saved.deinit();
    try std.testing.expect(saved.allDone());
    publisher.fail = false;
    const result = try control.observeAssistant("continue", &publisher);
    try std.testing.expect(result.completed and result.changed and !result.plan_ready);
    try testRawState(&control, .normal);
    try std.testing.expectEqual(@as(usize, 1), publisher.records.items.len);
    try std.testing.expect(publisher.records.items[0].complete);
}

test "plan control snapshots are detached and context follows committed progress" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    var copy = try control.snapshot();
    defer copy.deinit();
    try std.testing.expectEqual(@as(usize, 2), copy.steps.items.len);
    copy.steps.items[0].text[0] = 'X';
    copy.normal();
    try control.change(.execute, TestNoopPublisher{});
    _ = try control.observeAssistant("[DONE:1]", TestNoopPublisher{});
    const context = (try control.contextText()).?;
    defer std.testing.allocator.free(context);
    try std.testing.expect(std.mem.indexOf(u8, context, "1. Inspect the engine") == null);
    try std.testing.expect(std.mem.indexOf(u8, context, "2. Verify the runtime") != null);
    const status = try control.statusText();
    defer std.testing.allocator.free(status);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "Plan (execute):
        \\✓ Inspect the engine
        \\○ Verify the runtime"
    ).expectEqual(status);
    try control.change(.normal, TestNoopPublisher{});
    try std.testing.expect((try control.contextText()) == null);
}

const TestState = enum { normal, empty_plan, ready_plan, execute_plan, partial_plan };

// This helper allocates nothing, so rollback is checked while an injected
// allocator remains exhausted. Its expectations are literal independent data.
fn testRawState(control: *Control, expected: TestState) !void {
    try std.testing.expectEqual(control.state.mode, control.mode());
    try testRawPlan(&control.state, expected);
}

fn testRawPlan(state: *const plan.State, expected: TestState) !void {
    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(.{ .mode = state.mode, .steps = state.steps.items }, .{}, &writer);
    switch (expected) {
        .normal => try ohsnap.snap(@src(),
            \\[]u8
            \\  "{"mode":"normal","steps":[]}"
        ).expectEqual(writer.buffered()),
        .empty_plan => try ohsnap.snap(@src(),
            \\[]u8
            \\  "{"mode":"plan","steps":[]}"
        ).expectEqual(writer.buffered()),
        .ready_plan => try ohsnap.snap(@src(),
            \\[]u8
            \\  "{"mode":"plan","steps":[{"step":1,"text":"Inspect the engine","completed":false},{"step":2,"text":"Verify the runtime","completed":false}]}"
        ).expectEqual(writer.buffered()),
        .execute_plan => try ohsnap.snap(@src(),
            \\[]u8
            \\  "{"mode":"execute","steps":[{"step":1,"text":"Inspect the engine","completed":false},{"step":2,"text":"Verify the runtime","completed":false}]}"
        ).expectEqual(writer.buffered()),
        .partial_plan => try ohsnap.snap(@src(),
            \\[]u8
            \\  "{"mode":"execute","steps":[{"step":1,"text":"Inspect the engine","completed":true},{"step":2,"text":"Verify the runtime","completed":false}]}"
        ).expectEqual(writer.buffered()),
    }
}

test "plan control allocation failures cannot publish partial transitions or restore" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, source: *const pi_format.Session) !void {
            var control = Control.init(alloc);
            defer control.deinit();
            var publisher = TestPublisher{ .alloc = alloc };
            defer publisher.deinit();
            control.change(.enter, &publisher) catch |err| {
                try testRawState(&control, .normal);
                return err;
            };
            _ = control.observeAssistant(test_plan, &publisher) catch |err| {
                try testRawState(&control, .empty_plan);
                return err;
            };
            control.change(.execute, &publisher) catch |err| {
                try testRawState(&control, .ready_plan);
                return err;
            };
            _ = control.observeAssistant("[DONE:1]", &publisher) catch |err| {
                try testRawState(&control, .execute_plan);
                return err;
            };
            var copy = try control.snapshot();
            defer copy.deinit();
            if (try control.contextText()) |context| alloc.free(context);
            const status = try control.statusText();
            defer alloc.free(status);
            _ = control.observeAssistant("[DONE:2]", &publisher) catch |err| {
                try testRawState(&control, .partial_plan);
                return err;
            };
            _ = control.restoreSelected(source, "ma") catch |err| {
                try testRawState(&control, .normal);
                return err;
            };
            try std.testing.expectEqual(plan.Mode.execute, control.mode());
        }
    }.run, .{&session});
}

test "plan control concurrent snapshots keep each complete state coherent" {
    const Race = struct {
        control: *Control,
        failed: std.atomic.Value(bool) = .init(false),
        fn write(self: *@This()) void {
            self.run() catch {
                self.failed.store(true, .release);
            };
        }
        fn run(self: *@This()) !void {
            for (0..128) |_| {
                try self.control.change(.enter, TestNoopPublisher{});
                const parsed = try self.control.observeAssistant(test_plan, TestNoopPublisher{});
                if (!parsed.plan_ready) return error.MissingPlan;
                try self.control.change(.execute, TestNoopPublisher{});
                _ = try self.control.observeAssistant("[DONE:1]", TestNoopPublisher{});
                const done = try self.control.observeAssistant("[DONE:2]", TestNoopPublisher{});
                if (!done.completed) return error.MissingCompletion;
            }
        }
    };
    var control = Control.init(std.heap.page_allocator);
    defer control.deinit();
    var race = Race{ .control = &control };
    const thread = try std.Thread.spawn(.{}, Race.write, .{&race});
    var joined = false;
    defer if (!joined) thread.join();
    for (0..1024) |_| {
        var snapshot = try control.snapshot();
        defer snapshot.deinit();
        switch (snapshot.mode) {
            .normal => try std.testing.expectEqual(@as(usize, 0), snapshot.steps.items.len),
            .plan => try std.testing.expect(snapshot.steps.items.len == 0 or snapshot.steps.items.len == 2),
            .execute => try std.testing.expectEqual(@as(usize, 2), snapshot.steps.items.len),
        }
        for (snapshot.steps.items, 0..) |step, index| {
            try std.testing.expectEqual(index + 1, step.step);
            try std.testing.expect(std.unicode.utf8ValidateSlice(step.text));
            try std.testing.expect(step.text.len > 4);
        }
    }
    thread.join();
    joined = true;
    try std.testing.expect(!race.failed.load(.acquire));
}

test "plan control prepared restore owns selected state without changing live state" {
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    var prepared = blk: {
        var session = try pi_format.parseSession(std.testing.allocator, test_session);
        defer session.deinit();
        break :blk try control.prepareSelected(&session, "ma");
    };
    defer prepared.deinit();
    try testRawState(&control, .ready_plan);
    try std.testing.expect(prepared.found);
    const json = try prepared.state.dataJson();
    defer std.testing.allocator.free(json);
    try ohsnap.snap(@src(),
        \\[]u8
        \\  "{"mode":"execute","steps":[{"step":1,"text":"Branch A plan","completed":true},{"step":2,"text":"Branch A verify","completed":false}]}"
    ).expectEqual(json);
}

test "plan control discarded preparation preserves live state after document commit failure" {
    const Navigation = struct {
        fn fail(control: *Control, session: *const pi_format.Session) !void {
            var prepared = try control.prepareSelected(session, "pb");
            defer prepared.deinit();
            if (!prepared.found) return error.MissingPreparedPlan;
            return error.DocumentCommitFailed;
        }
    };
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    try std.testing.expectError(error.DocumentCommitFailed, Navigation.fail(&control, &session));
    try testRawState(&control, .ready_plan);
}

test "plan control accepts the exact prepared state without allocating" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing.allocator();
    var control = Control.init(alloc);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    var prepared = PreparedRestore{ .state = plan.State.init(alloc), .found = true };
    defer prepared.deinit();
    try prepared.state.restoreJson("{\"mode\":\"execute\",\"steps\":[{\"step\":1,\"text\":\"Inspect the engine\",\"completed\":true},{\"step\":2,\"text\":\"Verify the runtime\",\"completed\":false}]}");
    const allocations = failing.alloc_index;
    const resizes = failing.resize_index;
    failing.fail_index = allocations;
    failing.resize_fail_index = resizes;
    control.acceptPrepared(&prepared);
    try testRawState(&control, .partial_plan);
    try testRawPlan(&prepared.state, .ready_plan);
    try std.testing.expectEqual(allocations, failing.alloc_index);
    try std.testing.expectEqual(resizes, failing.resize_index);
    try std.testing.expect(!failing.has_induced_failure);
}

fn testPrepareRejected(control: *Control, session: *const pi_format.Session, leaf: []const u8, wanted: anyerror) !void {
    var prepared = control.prepareSelected(session, leaf) catch |err| {
        try std.testing.expectEqual(wanted, err);
        return;
    };
    defer prepared.deinit();
    return error.ExpectedPreparationError;
}

test "plan control preparation rejects malformed selected records and ancestry without changing live state" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    for ([_][]const u8{ "broken", "missing-data" }) |leaf| {
        try testPrepareRejected(&control, &session, leaf, error.InvalidPlan);
        try testRawState(&control, .ready_plan);
    }
    try testPrepareRejected(&control, &session, "absent", error.UnknownEntry);
    try testRawState(&control, .ready_plan);
    const root = session.findEntryMut("u1").?;
    try root.obj.put(session.arena.allocator(), "parentId", .{ .string = "missing" });
    try testPrepareRejected(&control, &session, "ma", error.MissingParent);
    try testRawState(&control, .ready_plan);
    try root.obj.put(session.arena.allocator(), "parentId", .{ .string = "ma" });
    try testPrepareRejected(&control, &session, "ma", error.CyclicParentGraph);
    try testRawState(&control, .ready_plan);
}

test "plan control preparation distinguishes explicit root from a saved normal record" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    var control = Control.init(std.testing.allocator);
    defer control.deinit();
    try control.change(.enter, TestNoopPublisher{});
    _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
    var root = try control.prepareSelected(&session, null);
    defer root.deinit();
    try std.testing.expect(!root.found);
    try testRawPlan(&root.state, .normal);
    try testRawState(&control, .ready_plan);
    var normal = try control.prepareSelected(&session, "nb");
    defer normal.deinit();
    try std.testing.expect(normal.found);
    try testRawPlan(&normal.state, .normal);
    try testRawState(&control, .ready_plan);
    control.acceptPrepared(&normal);
    try testRawState(&control, .normal);
}

test "plan control allocation failures release preparation without changing live state" {
    var session = try pi_format.parseSession(std.testing.allocator, test_session);
    defer session.deinit();
    // SafeAllocator remap success depends on bucket fill. Always take the
    // allocate/copy path so each failure index names the same allocation.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), struct {
        fn run(alloc: std.mem.Allocator, source: *const pi_format.Session) !void {
            var control = Control.init(alloc);
            defer control.deinit();
            try control.change(.enter, TestNoopPublisher{});
            _ = try control.observeAssistant(test_plan, TestNoopPublisher{});
            var prepared = control.prepareSelected(source, "ma") catch |err| {
                try testRawState(&control, .ready_plan);
                return err;
            };
            defer prepared.deinit();
            try std.testing.expect(prepared.found);
            try std.testing.expectEqual(plan.Mode.execute, prepared.state.mode);
            try testRawState(&control, .ready_plan);
        }
    }.run, .{&session});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}
