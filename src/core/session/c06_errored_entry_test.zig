//! CORE-06 inc 6 (T12 D14): one errored assistant entry per failed response, and a response
//! that never got a stop is still written when the store is closed.
const std = @import("std");
const iog = @import("iog");
const schema = @import("schema.zig");
const writer_mod = @import("writer.zig");
const fs_store = @import("fs_store.zig");
const pi = @import("pi_format.zig");

const Event = schema.Event;

fn assistants(alloc: std.mem.Allocator, dir: std.Io.Dir) !struct { session: pi.Session, count: usize } {
    var s = try pi.readSessionFile(alloc, dir, "s1.jsonl");
    errdefer s.deinit();
    var n: usize = 0;
    for (s.entries.items) |*e| {
        if (e.kind != .message) continue;
        if (std.mem.eql(u8, e.messageRole() orelse "", "assistant")) n += 1;
    }
    return .{ .session = s, .count = n };
}

test "C06 a response that fails is one errored assistant entry with its error text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var w = try writer_mod.Writer.init(alloc, tmp.dir, .{});
    defer w.deinit();
    try w.appendBuffered("s1", .{ .data = .{ .prompt = .{ .text = "go" } } });
    try w.appendBuffered("s1", .{ .data = .{ .text = .{ .text = "partial" } } });
    try w.appendBuffered("s1", .{ .data = .{ .err = .{ .text = "boom" } } });
    try w.appendBuffered("s1", .{ .data = .{ .stop = .{ .reason = .err } } });
    var got = try assistants(alloc, tmp.dir);
    defer got.session.deinit();
    try std.testing.expectEqual(@as(usize, 1), got.count);
    for (got.session.entries.items) |*e| {
        if (!std.mem.eql(u8, e.messageRole() orelse "", "assistant")) continue;
        const msg = e.messageObject().?;
        try std.testing.expectEqualStrings("error", msg.get("stopReason").?.string);
        try std.testing.expectEqualStrings("boom", msg.get("errorMessage").?.string);
        try std.testing.expectEqualStrings("partial", msg.get("content").?.array.items[0].object.get("text").?.string);
    }
}

test "C06 an error with no partial text and the stop after it is still one entry" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var w = try writer_mod.Writer.init(alloc, tmp.dir, .{});
    defer w.deinit();
    try w.appendBuffered("s1", .{ .data = .{ .prompt = .{ .text = "go" } } });
    try w.appendBuffered("s1", .{ .data = .{ .err = .{ .text = "503 busy" } } });
    try w.appendBuffered("s1", .{ .data = .{ .stop = .{ .reason = .err } } });
    var got = try assistants(alloc, tmp.dir);
    defer got.session.deinit();
    try std.testing.expectEqual(@as(usize, 1), got.count);
}

test "C06 closing the store writes a response that never got a stop" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = try tmp.dir.openDir(iog.get(), ".", .{ .iterate = true });
    var store = try fs_store.Store.init(.{ .alloc = alloc, .dir = dir, .flush = .{ .always = {} } });
    try store.session_store.append("s1", .{ .data = .{ .prompt = .{ .text = "go" } } });
    try store.session_store.append("s1", .{ .data = .{ .text = .{ .text = "last words" } } });
    store.deinit();
    var got = try assistants(alloc, tmp.dir);
    defer got.session.deinit();
    try std.testing.expectEqual(@as(usize, 1), got.count);
    _ = &dir;
}
