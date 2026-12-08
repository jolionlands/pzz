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
