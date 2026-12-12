//! Run-local event history for interactive sessions with persistence disabled.
const std = @import("std");
const iog = @import("iog");
const session = @import("../session.zig");
const Event = session.Event;

pub const Store = struct {
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, deinit).vt },
    alloc: std.mem.Allocator,
    histories: std.StringHashMapUnmanaged(std.ArrayList(Event)) = .empty,
    mutex: std.Io.Mutex = .init,

    fn append(self: *Store, sid: []const u8, event: Event) !void {
        const copy = try event.dupe(self.alloc);
        errdefer copy.free(self.alloc);
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        if (self.histories.getPtr(sid)) |events| return events.append(self.alloc, copy);

        const key = try self.alloc.dupe(u8, sid);
        errdefer self.alloc.free(key);
        var events: std.ArrayList(Event) = .empty;
        errdefer events.deinit(self.alloc);
        try events.append(self.alloc, copy);
        try self.histories.put(self.alloc, key, events);
    }

    /// The exported private transcript is linear. Copy its original events
    /// so tool payloads and reasoning survive a clone without a disk round trip.
    /// Publish a complete snapshot. Ownership of the events and their
    /// backing slice passes to this store only when insertion succeeds.
    pub fn adopt(self: *Store, dest: []const u8, events: []Event) !void {
        const key = try self.alloc.dupe(u8, dest);
        errdefer self.alloc.free(key);
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        if (self.histories.contains(dest)) return error.SessionAlreadyExists;
        try self.histories.put(self.alloc, key, .fromOwnedSlice(events));
    }

    pub fn forkBefore(self: *Store, src: []const u8, dest: []const u8, before_prompt: ?usize) !void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        if (self.histories.contains(dest)) return error.SessionAlreadyExists;
        const original = self.histories.get(src) orelse return error.SessionNotFound;
        const stop = if (before_prompt) |index| blk: {
            var prompts: usize = 0;
            for (original.items, 0..) |ev, pos| {
                if (ev.data != .prompt) continue;
                if (prompts == index) break :blk pos;
                prompts += 1;
            }
            return error.InvalidNavigationTarget;
        } else original.items.len;

        const key = try self.alloc.dupe(u8, dest);
        errdefer self.alloc.free(key);
        var events = try std.ArrayList(Event).initCapacity(self.alloc, stop + @as(usize, @intFromBool(before_prompt != null)));
        errdefer {
            for (events.items) |event| event.free(self.alloc);
            events.deinit(self.alloc);
        }
        for (original.items[0..stop]) |ev| events.appendAssumeCapacity(try ev.dupe(self.alloc));
        if (before_prompt != null) {
            const boundary = original.items[stop];
            // Selection and custom events are emitted before the prompt.
            if (boundary.state != null or boundary.custom != null) {
                const prior: Event = .{ .state = boundary.state, .custom = boundary.custom, .at_ms = boundary.at_ms };
                events.appendAssumeCapacity(try prior.dupe(self.alloc));
            }
        }
        try self.histories.put(self.alloc, key, events);
    }

    fn replay(self: *Store, sid: []const u8) !*session.Reader {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        const history = self.histories.get(sid) orelse return error.FileNotFound;
        const result = try self.alloc.create(Snapshot);
        errdefer self.alloc.destroy(result);
        // Payloads live until store shutdown. Copy the event headers so an append
        // can grow the original list while this reader walks its snapshot.
        result.* = .{ .alloc = self.alloc, .events = try self.alloc.dupe(Event, history.items) };
        return &result.reader;
    }

    fn deinit(self: *Store) void {
        var it = self.histories.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |event| event.free(self.alloc);
            entry.value_ptr.deinit(self.alloc);
        }
        self.histories.deinit(self.alloc);
    }
};

const Snapshot = struct {
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), next, deinit).vt },
    alloc: std.mem.Allocator,
    events: []Event,
    pos: usize = 0,

    fn next(self: *Snapshot) !?Event {
        if (self.pos == self.events.len) return null;
        const event = self.events[self.pos];
        self.pos += 1;
        return event;
    }

    fn deinit(self: *Snapshot) void {
        self.alloc.free(self.events);
        self.alloc.destroy(self);
    }
};

test "private session history owns its payloads and replays independent snapshots" {
    var memory = Store{ .alloc = std.testing.allocator };
    const store = &memory.session_store;
    defer store.deinit();
    var prompt = "first".*;
    try store.append("one", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = &prompt } } });
    prompt[0] = 'X';
    const first = try store.replay("one");
    defer first.deinit();
    try store.append("one", .{ .at_ms = 2, .data = .{ .text = .{ .text = "reply" } } });
    try std.testing.expectEqualStrings("first", (try first.next()).?.data.prompt.text);
    try std.testing.expect(try first.next() == null);
    const both = try store.replay("one");
    defer both.deinit();
    try std.testing.expectEqualStrings("first", (try both.next()).?.data.prompt.text);
    try std.testing.expectEqualStrings("reply", (try both.next()).?.data.text.text);
    try std.testing.expectError(error.FileNotFound, store.replay("two"));
    try store.append("two", .{ .at_ms = 3, .data = .{ .tool_call = .{ .id = "call", .name = "echo", .args = "{}" } } });
    try store.append("two", .{ .at_ms = 4, .data = .{ .tool_result = .{ .id = "call", .output = "tool output" } } });
    const fresh = try store.replay("two");
    defer fresh.deinit();
    try std.testing.expectEqualStrings("call", (try fresh.next()).?.data.tool_call.id);
    try std.testing.expectEqualStrings("tool output", (try fresh.next()).?.data.tool_result.output);
    try std.testing.expect(try fresh.next() == null);
    var independent = Store{ .alloc = std.testing.allocator };
    defer independent.session_store.deinit();
    try std.testing.expectError(error.FileNotFound, independent.session_store.replay("one"));
}

fn privateForkExercise(a: std.mem.Allocator) !void {
    var memory = Store{ .alloc = a };
    const store = &memory.session_store;
    defer store.deinit();
    try store.append("one", .{ .data = .{ .prompt = .{ .text = "first" } } });
    try store.append("one", .{ .data = .{ .text = .{ .text = "answer" } } });
    try store.append("one", .{ .state = .{ .provider = "a", .model = "m", .thinking = "high" }, .data = .{ .prompt = .{ .text = "second" } } });
    try memory.forkBefore("one", "two", 1);
    try std.testing.expectError(error.SessionAlreadyExists, memory.forkBefore("one", "two", null));
    try memory.forkBefore("two", "three", null);
    try std.testing.expectError(error.InvalidNavigationTarget, memory.forkBefore("one", "invalid", 2));
    try std.testing.expect(!memory.histories.contains("invalid"));
    const source = memory.histories.get("one").?.items;
    const copied = memory.histories.get("three").?.items;
    try std.testing.expectEqual(@as(usize, 3), copied.len);
    try std.testing.expectEqualStrings("first", copied[0].data.prompt.text);
    try std.testing.expect(source[0].data.prompt.text.ptr != copied[0].data.prompt.text.ptr);
    try std.testing.expectEqualStrings("answer", copied[1].data.text.text);
    try std.testing.expect(copied[2].data == .noop);
    try std.testing.expectEqualStrings("high", copied[2].state.?.thinking);
    try std.testing.expectEqualStrings("second", source[2].data.prompt.text);
}

test "PZZ RPC branches clone private events and keep prompt state with failure cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, privateForkExercise, .{});
}
