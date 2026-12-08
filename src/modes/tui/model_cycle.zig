//! Pure model-cycle decision behind Ctrl+P / Shift+Ctrl+P.
//!
//! The caller owns the model id list and keeps it alive; this module never
//! allocates and never copies an id. `step` is the whole Ctrl+P decision and
//! holds no state, so it cannot go stale when the model is changed elsewhere.
//! `Cycle` is that same decision kept as explicit selection state, for a
//! caller that wants to remember the position between cycles. A model the
//! caller does not know has no position in the list, so the next cycle
//! restarts at the first entry (or the last one going backwards).
//!
//! Contract (mirrors what the runtime's cycling did before this was pulled
//! out into pure state):
//!   - empty list          -> `step` returns null, `next`/`prev` stay unset
//!   - no position yet     -> `next` picks the first model, `prev` the last
//!   - selected last entry -> `next` wraps to the first
//!   - selected first entry-> `prev` wraps to the last

const std = @import("std");

pub const Cycle = struct {
    /// Model ids in cycle order. Owned by the caller; borrowed here.
    models: []const []const u8 = &.{},
    /// Selected entry, or null when nothing is selected yet.
    index: ?usize = null,

    pub fn init(models: []const []const u8) Cycle {
        return .{ .models = models, .index = null };
    }

    /// Swap the model list (config change, `/models` reload) and clear the
    /// selection, so the next cycle starts from a clean state.
    pub fn set(self: *Cycle, models: []const []const u8) void {
        self.models = models;
        self.reset();
    }

    /// Drop the selection without touching the list.
    pub fn reset(self: *Cycle) void {
        self.index = null;
    }

    pub fn len(self: *const Cycle) usize {
        return self.models.len;
    }

    /// Currently selected model id, or null when nothing is selected.
    pub fn current(self: *const Cycle) ?[]const u8 {
        const i = self.index orelse return null;
        return self.models[i];
    }

    /// Position of `id` in the list, or null when it is not offered.
    pub fn indexOf(self: *const Cycle, id: []const u8) ?usize {
        for (self.models, 0..) |m, i| {
            if (std.mem.eql(u8, m, id)) return i;
        }
        return null;
    }

    /// Select by index. Out-of-range (including an empty list) is rejected and
    /// leaves the current selection untouched.
    pub fn select(self: *Cycle, i: usize) bool {
        if (i >= self.models.len) return false;
        self.index = i;
        return true;
    }

    /// Adopt a model chosen elsewhere (config, CLI, `/model`). An id that is
    /// not in the list clears the selection rather than silently keeping a
    /// stale index, so the next `next` starts at the first model.
    pub fn adopt(self: *Cycle, id: []const u8) void {
        self.index = self.indexOf(id);
    }

    /// Advance one entry, wrapping at the end. Null for an empty list.
    pub fn next(self: *Cycle) ?[]const u8 {
        if (self.models.len == 0) return null;
        self.index = if (self.index) |i| (i + 1) % self.models.len else 0;
        return self.current();
    }

    /// Step back one entry, wrapping at the start. Null for an empty list.
    pub fn prev(self: *Cycle) ?[]const u8 {
        if (self.models.len == 0) return null;
        const last = self.models.len - 1;
        self.index = if (self.index) |i| (if (i == 0) last else i - 1) else last;
        return self.current();
    }
};

/// Which way `step` moves through the scope.
pub const Direction = enum {
    /// Ctrl+P: the model after the current one.
    next,
    /// Shift+Ctrl+P: the model before the current one.
    prev,
};

/// The model id a scope entry names: pi's scope holds `provider/id` refs, pz
/// also keeps bare ids (a native run's built-in model list).
fn refModelId(ref: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, ref, '/') orelse return ref;
    return ref[slash + 1 ..];
}

/// Whether `ref` names the model `current`.
///
/// pi finds the running model in the scope with `modelsAreEqual` (provider and
/// id: `_cycleScopedModel`), so the first Ctrl+P moves to the next model and
/// never lands on the current one again. pz's running model is the bare id
/// while a scoped entry is `provider/id`, so the id is what is compared here.
fn namesCurrent(ref: []const u8, current: []const u8) bool {
    if (std.mem.eql(u8, ref, current)) return true;
    return std.mem.eql(u8, refModelId(ref), refModelId(current));
}

/// The model that follows `current` in `scope`, or null for an empty scope.
///
/// `scope` is the caller's cycle list: the `--models` patterns when they are
/// set, every known model otherwise. This is the whole Ctrl+P decision and it
/// holds no state, so it stays correct when the model is changed elsewhere.
///
/// Both ends wrap around. A `current` the scope does not offer has no position
/// in it, so `next` starts at the first entry and `prev` at the last. The
/// result borrows from `scope`: nothing is copied and nothing is allocated.
pub fn step(scope: []const []const u8, current: []const u8, dir: Direction) ?[]const u8 {
    if (scope.len == 0) return null;
    var i: usize = 0;
    while (i < scope.len) : (i += 1) {
        if (!namesCurrent(scope[i], current)) continue;
        const next_idx = switch (dir) {
            .next => (i + 1) % scope.len,
            .prev => if (i == 0) scope.len - 1 else i - 1,
        };
        return scope[next_idx];
    }
    return switch (dir) {
        .next => scope[0],
        .prev => scope[scope.len - 1],
    };
}

// -- Tests --

const fixture = [_][]const u8{ "alpha", "beta", "gamma" };

test "empty list gives null both ways and stays unselected" {
    var c = Cycle.init(&.{});
    try std.testing.expectEqual(@as(?[]const u8, null), c.next());
    try std.testing.expectEqual(@as(?[]const u8, null), c.prev());
    try std.testing.expectEqual(@as(?[]const u8, null), c.current());
    try std.testing.expectEqual(@as(?usize, null), c.index);
    try std.testing.expectEqual(@as(usize, 0), c.len());
}

test "next walks forward then wraps" {
    var c = Cycle.init(&fixture);
    try std.testing.expectEqualStrings("alpha", c.next().?);
    try std.testing.expectEqualStrings("beta", c.next().?);
    try std.testing.expectEqualStrings("gamma", c.next().?);
    try std.testing.expectEqualStrings("alpha", c.next().?);
    try std.testing.expectEqual(@as(?usize, 0), c.index);
}

test "prev walks backward then wraps" {
    var c = Cycle.init(&fixture);
    try std.testing.expectEqualStrings("gamma", c.prev().?);
    try std.testing.expectEqualStrings("beta", c.prev().?);
    try std.testing.expectEqualStrings("alpha", c.prev().?);
    try std.testing.expectEqualStrings("gamma", c.prev().?);
    try std.testing.expectEqual(@as(?usize, 2), c.index);
}

test "full forward lap returns to the starting model" {
    var c = Cycle.init(&fixture);
    try std.testing.expect(c.select(0));
    var i: usize = 0;
    while (i < fixture.len) : (i += 1) _ = c.next();
    try std.testing.expectEqualStrings("alpha", c.current().?);
    try std.testing.expectEqual(@as(?usize, 0), c.index);
}

test "single entry cycles to itself" {
    const one = [_][]const u8{"solo"};
    var c = Cycle.init(&one);
    try std.testing.expectEqualStrings("solo", c.next().?);
    try std.testing.expectEqualStrings("solo", c.next().?);
    try std.testing.expectEqualStrings("solo", c.prev().?);
    try std.testing.expectEqual(@as(?usize, 0), c.index);
}

test "select by index then cycle from there" {
    var c = Cycle.init(&fixture);
    try std.testing.expect(c.select(1));
    try std.testing.expectEqualStrings("beta", c.current().?);
    try std.testing.expectEqualStrings("gamma", c.next().?);
    try std.testing.expectEqualStrings("beta", c.prev().?);
}

test "select rejects out of range and keeps current selection" {
    var c = Cycle.init(&fixture);
    try std.testing.expect(c.select(2));
    try std.testing.expect(!c.select(3));
    try std.testing.expectEqual(@as(?usize, 2), c.index);
    var empty = Cycle.init(&.{});
    try std.testing.expect(!empty.select(0));
    try std.testing.expectEqual(@as(?usize, null), empty.index);
}

test "adopt picks a listed model and clears on an unlisted one" {
    var c = Cycle.init(&fixture);
    c.adopt("gamma");
    try std.testing.expectEqualStrings("gamma", c.current().?);
    try std.testing.expectEqualStrings("alpha", c.next().?);

    c.adopt("not-in-list");
    try std.testing.expectEqual(@as(?[]const u8, null), c.current());
    // Unlisted adoption restarts the cycle at the first model.
    try std.testing.expectEqualStrings("alpha", c.next().?);
    try std.testing.expectEqualStrings("gamma", c.prev().?);
}

test "reset drops selection and restarts at the ends" {
    var c = Cycle.init(&fixture);
    try std.testing.expectEqualStrings("alpha", c.next().?);
    c.reset();
    try std.testing.expectEqual(@as(?usize, null), c.index);
    try std.testing.expectEqual(@as(?[]const u8, null), c.current());
    try std.testing.expectEqualStrings("alpha", c.next().?);
    c.reset();
    try std.testing.expectEqualStrings("gamma", c.prev().?);
}

test "set swaps the list and clears the selection" {
    var c = Cycle.init(&fixture);
    try std.testing.expectEqualStrings("alpha", c.next().?);
    const other = [_][]const u8{"one", "two"};
    c.set(&other);
    try std.testing.expectEqual(@as(?[]const u8, null), c.current());
    try std.testing.expectEqual(@as(usize, 2), c.len());
    try std.testing.expectEqualStrings("one", c.next().?);
    try std.testing.expectEqualStrings("two", c.next().?);
    try std.testing.expectEqualStrings("one", c.next().?);
}

test "indexOf finds listed ids only" {
    const c = Cycle.init(&fixture);
    try std.testing.expectEqual(@as(?usize, 0), c.indexOf("alpha"));
    try std.testing.expectEqual(@as(?usize, 2), c.indexOf("gamma"));
    try std.testing.expectEqual(@as(?usize, null), c.indexOf("delta"));
    try std.testing.expectEqual(@as(?usize, null), Cycle.init(&.{}).indexOf("alpha"));
}

test "duplicate ids resolve to the first occurrence" {
    const dup = [_][]const u8{ "same", "same", "other" };
    var c = Cycle.init(&dup);
    try std.testing.expectEqual(@as(?usize, 0), c.indexOf("same"));
    c.adopt("same");
    try std.testing.expectEqual(@as(?usize, 0), c.index);
    try std.testing.expectEqualStrings("same", c.next().?);
}

// -- step: the stateless cycling decision the runtime calls --

test "step over an empty scope returns null" {
    try std.testing.expectEqual(@as(?[]const u8, null), step(&.{}, "alpha", .next));
    try std.testing.expectEqual(@as(?[]const u8, null), step(&.{}, "alpha", .prev));
    try std.testing.expectEqual(@as(?[]const u8, null), step(&.{}, "", .next));
    try std.testing.expectEqual(@as(?[]const u8, null), step(&.{}, "", .prev));
}

test "step over a one-entry scope stays on that entry" {
    const one = [_][]const u8{"solo"};
    try std.testing.expectEqualStrings("solo", step(&one, "solo", .next).?);
    try std.testing.expectEqualStrings("solo", step(&one, "solo", .prev).?);
    // A model the scope never offered still has nowhere else to go.
    try std.testing.expectEqualStrings("solo", step(&one, "other", .next).?);
    try std.testing.expectEqualStrings("solo", step(&one, "other", .prev).?);
}

test "step wraps at both ends" {
    try std.testing.expectEqualStrings("gamma", step(&fixture, "alpha", .prev).?);
    try std.testing.expectEqualStrings("beta", step(&fixture, "alpha", .next).?);
    try std.testing.expectEqualStrings("alpha", step(&fixture, "gamma", .next).?);
    try std.testing.expectEqualStrings("beta", step(&fixture, "gamma", .prev).?);
}

test "step walks a full lap in each direction and lands back where it started" {
    var cur: []const u8 = "gamma";
    var i: usize = 0;
    while (i < fixture.len) : (i += 1) cur = step(&fixture, cur, .next).?;
    try std.testing.expectEqualStrings("gamma", cur);
    cur = "gamma";
    i = 0;
    while (i < fixture.len) : (i += 1) cur = step(&fixture, cur, .prev).?;
    try std.testing.expectEqualStrings("gamma", cur);
}

test "step from a model outside the scope starts at the ends" {
    try std.testing.expectEqualStrings("alpha", step(&fixture, "not-in-scope", .next).?);
    try std.testing.expectEqualStrings("gamma", step(&fixture, "not-in-scope", .prev).?);
    try std.testing.expectEqualStrings("alpha", step(&fixture, "", .next).?);
    try std.testing.expectEqualStrings("gamma", step(&fixture, "", .prev).?);
}

test "step uses the first entry when the scope repeats an id" {
    const dup = [_][]const u8{ "same", "same", "other" };
    try std.testing.expectEqualStrings("same", step(&dup, "same", .next).?);
    try std.testing.expectEqualStrings("other", step(&dup, "same", .prev).?);
}

test "step borrows the scope entry instead of copying it" {
    try std.testing.expect(step(&fixture, "alpha", .next).?.ptr == fixture[1].ptr);
    try std.testing.expect(step(&fixture, "gamma", .next).?.ptr == fixture[0].ptr);
}

test "UXR2-29 Ctrl+P steps from the model pz runs, not from the scope spelling" {
    // pi `core/agent-session.js` `_cycleScopedModel`:
    //   `let currentIndex = scopedModels.findIndex((sm) => modelsAreEqual(sm.model, currentModel));`
    //   `const nextIndex = direction === "forward" ? (currentIndex + 1) % len : (currentIndex - 1 + len) % len;`
    // pi finds the *current* model in the scope by `modelsAreEqual` (provider
    // and id), so the first Ctrl+P from the running model lands on the next
    // one: `Switched to Stub 2`, never on the current model again.
    //
    // pz's scope holds `provider/id` refs while the running model is the bare
    // id, so an exact string match found nothing and the first press restarted
    // the scope at its first entry -- `Switched to Stub 1`.
    const scope = [_][]const u8{ "stub/stub-1", "stub/stub-2" };
    try std.testing.expectEqualStrings("stub/stub-2", step(&scope, "stub-1", .next).?);
    // Backwards from the first model wraps to the last, as pi's `-1 + len` does.
    try std.testing.expectEqualStrings("stub/stub-2", step(&scope, "stub-1", .prev).?);
    // From the second model forwards wraps to the first.
    try std.testing.expectEqualStrings("stub/stub-1", step(&scope, "stub-2", .next).?);
    try std.testing.expectEqualStrings("stub/stub-1", step(&scope, "stub-2", .prev).?);
    // A model outside the scope keeps pi's `currentIndex = -1` restart.
    try std.testing.expectEqualStrings("stub/stub-1", step(&scope, "other", .next).?);
    try std.testing.expectEqualStrings("stub/stub-2", step(&scope, "other", .prev).?);
}

test "step and the stateful Cycle agree in both directions" {
    var c = Cycle.init(&fixture);
    var cur: []const u8 = "not-in-scope";
    var i: usize = 0;
    while (i < fixture.len * 2 + 1) : (i += 1) {
        const via_step = step(&fixture, cur, .next);
        try std.testing.expectEqual(via_step, c.next());
        cur = via_step.?;
    }
    c.adopt("gamma");
    cur = "gamma";
    i = 0;
    while (i < fixture.len * 2 + 1) : (i += 1) {
        const via_step = step(&fixture, cur, .prev);
        try std.testing.expectEqual(via_step, c.prev());
        cur = via_step.?;
    }
}

test "step and the stateful Cycle agree when the current model is off the scope" {
    var c = Cycle.init(&fixture);
    // Adopting a model the scope does not offer drops the selection, so a
    // backwards step has no position and restarts at the last entry.
    c.adopt("not-in-scope");
    try std.testing.expectEqual(@as(?usize, null), c.index);
    try std.testing.expectEqualStrings("gamma", c.prev().?);
    try std.testing.expectEqualStrings("alpha", step(&fixture, "not-in-scope", .next).?);
    try std.testing.expectEqualStrings("gamma", step(&fixture, "not-in-scope", .prev).?);
}