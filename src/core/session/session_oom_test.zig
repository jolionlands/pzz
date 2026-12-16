//! SESSION-OOM: a session store that publishes a long session.
//!
//! A run's session store publishes the whole document on every flush: the
//! file's bytes, the parsed document and the re-serialized copy are the
//! working set of that flush. The working set has to be released when the
//! flush ends. A caller's arena never gives memory back, so a flush that took
//! its working set from one kept a whole session's worth of memory per
//! flush: a long session ran out of memory, and the flush that closed it was
//! the one that failed with OutOfMemory.
const std = @import("std");
const iog = @import("iog");
const session = @import("../session.zig");
const fs_store = @import("fs_store.zig");

/// An allocator with a memory limit: an allocation that would take the live
/// total past the budget fails, the way a laptop runs out of memory.
const Budget = struct {
    child: std.mem.Allocator,
    budget: usize,
    live: usize = 0,
    peak: usize = 0,

    fn init(child: std.mem.Allocator, budget: usize) Budget {
        return .{ .child = child, .budget = budget };
    }

    fn take(self: *Budget, len: usize) bool {
        const next = self.live + len;
        if (next > self.budget) return false;
        self.live = next;
        if (next > self.peak) self.peak = next;
        return true;
    }

    fn give(self: *Budget, len: usize) void {
        self.live -= len;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (!self.take(len)) return null;
        return self.child.rawAlloc(len, alignment, ret_addr) orelse {
            self.give(len);
            return null;
        };
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            if (!self.take(new_len - memory.len)) return false;
        } else self.give(memory.len - new_len);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            if (!self.take(new_len - memory.len)) return null;
        } else self.give(memory.len - new_len);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.give(memory.len);
        self.child.rawFree(memory, alignment, ret_addr);
    }

    fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
};

/// A tool result of the size the report names: 8 KiB to 25 KiB.
fn toolResult(alloc: std.mem.Allocator, len: usize) ![]u8 {
    const out = try alloc.alloc(u8, len);
    for (out, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
    return out;
}

test "B6-F4 replay keeps the full selected tool result without storing rewrite snapshots" {
    const alloc = std.testing.allocator;
    const old = try toolResult(alloc, 512 * 1024);
    defer alloc.free(old);
    const kept = old[0 .. 96 * 1024];
    const raw = try std.mem.concat(alloc, u8, &.{
        "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n" ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"old\",\"content\":\"",
        old,
        "\"}}\n" ++
            "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"toolResult\",\"toolCallId\":\"keep\",\"content\":[{\"type\":\"text\",\"text\":\"",
        kept,
        "\"}]}}\n" ++
            "{\"type\":\"message\",\"id\":\"side\",\"parentId\":\"a\",\"message\":{\"role\":\"user\",\"content\":\"off branch\"}}\n" ++
            "{\"type\":\"compaction\",\"id\":\"c\",\"parentId\":\"b\",\"summary\":\"summary\",\"firstKeptEntryId\":\"b\"}\n",
    });
    defer alloc.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });

    // Space for the input, the decoded tree and the selected events. Two
    // more copies of every line for a future rewrite would exceed this.
    const space = try alloc.alloc(u8, 3 * raw.len);
    defer alloc.free(space);
    var fixed = std.heap.FixedBufferAllocator.init(space);
    var rdr = try session.ReplayReader.init(fixed.allocator(), tmp.dir, "s", .{});
    defer rdr.deinit();
    try std.testing.expectEqualStrings("summary", (try rdr.next()).?.data.prompt.text);
    const result = (try rdr.next()).?.data.tool_result;
    try std.testing.expectEqualStrings("keep", result.id);
    try std.testing.expectEqualStrings(kept, result.output);
    try std.testing.expect((try rdr.next()) == null);
    try std.testing.expectEqual(@as(usize, 5), rdr.line());
}

test "B6-F4 filesystem replay work belongs to the reader outside the run arena" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try toolResult(alloc, 96 * 1024);
    defer alloc.free(text);
    const raw = try std.mem.concat(alloc, u8, &.{
        "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n" ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"",
        text,
        "\"}}\n",
    });
    defer alloc.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var storage: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var documents = std.testing.FailingAllocator.init(alloc, .{});
    {
        var model = try session.ReplayReader.initForStore(alloc, documents.allocator(), tmp.dir, "s", .{});
        defer model.deinit();
        // The document is gone before any borrowed event is consumed.
        try std.testing.expect(documents.allocated_bytes >= raw.len);
        try std.testing.expectEqual(documents.allocated_bytes, documents.freed_bytes);
        try std.testing.expectEqualStrings(text, (try model.next()).?.data.prompt.text);
    }
    var store = try fs_store.Store.init(.{
        .alloc = fixed.allocator(),
        .work = alloc,
        .document_work = documents.allocator(),
        .dir = try tmp.dir.openDir(iog.get(), ".", .{}),
    });
    defer store.deinit();
    for ([_]bool{ false, true, false }) |view| {
        const ss = store.sessionStore();
        const before = documents.allocated_bytes;
        const rdr = if (view) try ss.replayView("s") else try ss.replay("s");
        defer rdr.deinit();
        if (view) {
            try std.testing.expectEqual(before, documents.allocated_bytes);
        } else {
            try std.testing.expect(documents.allocated_bytes - before >= raw.len);
            // The store keeps a separate arena alive for the model events.
            try std.testing.expect(documents.allocated_bytes > documents.freed_bytes);
        }
        const prompt = (try rdr.next()).?.data.prompt.text;
        try std.testing.expect((try rdr.next()) == null);
        try std.testing.expectEqualStrings(text, prompt);
    }
    try std.testing.expectEqual(documents.allocated_bytes, documents.freed_bytes);
}

test "B6-F4 display avoids rewrite snapshots for uncut entries and cannot publish excerpts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try toolResult(alloc, 256 * 1024);
    defer alloc.free(text);
    for ([_]bool{ false, true }) |tool| {
        const raw = try std.mem.concat(alloc, u8, &.{
            "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n" ++
                "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":",
            if (tool) "\"toolResult\",\"toolCallId\":\"t\"" else "\"user\"",
            ",\"content\":[{\"type\":\"text\",\"text\":\"",
            text,
            "\"}]}}\n",
        });
        defer alloc.free(raw);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
        const space = try alloc.alloc(u8, 3 * raw.len);
        defer alloc.free(space);
        var fixed = std.heap.FixedBufferAllocator.init(space);
        var stats: session.display.Stats = .{};
        var shown = try session.display.load(fixed.allocator(), tmp.dir, "s", .{}, &stats);
        defer shown.deinit();
        const body = shown.findEntry("a").?.messageContent().?.items[0].object.get("text").?.string;
        if (tool) {
            try std.testing.expectEqual(@as(usize, 1), stats.elided);
            try std.testing.expect(body.len < 9 * 1024);
            try std.testing.expect(std.mem.startsWith(u8, body, text[0..8192]));
        } else try std.testing.expectEqualStrings(text, body);
        try std.testing.expectError(error.ReadOnlySession, session.pi_format.writeSessionAlloc(fixed.allocator(), &shown));
    }
}

test "B6-F4 display excerpts stay read-only through a rename and a fork" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        \\{"type":"session","version":3,"id":"s"}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"request"}}
        \\{"type":"message","id":"t","parentId":"u","message":{"role":"toolResult","toolCallId":"c","content":[{"type":"text","text":"visible plus the hidden tail"}]}}
        \\
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var shown = try session.display.load(alloc, tmp.dir, "s", .{ .cap = 32, .excerpt = 7 }, null);
    defer shown.deinit();
    try std.testing.expectError(error.ReadOnlySession, session.document.save(alloc, tmp.dir, "s", &shown));
    try std.testing.expectError(error.ReadOnlySession, session.document.saveExclusive(alloc, tmp.dir, "copy", &shown));

    var writer = try session.Writer.init(alloc, tmp.dir, .{});
    defer writer.deinit();
    try writer.appendName("s", "renamed", 1);
    try session.fork.copySession(alloc, tmp.dir, "s", tmp.dir, "copy");
    var copy = try session.document.load(alloc, tmp.dir, "copy");
    defer copy.deinit();
    const title = for (copy.entries.items) |*entry| {
        if (entry.sessionName()) |name| break name;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("renamed", title);
    const whole = copy.findEntry("t").?.messageContent().?.items[0].object.get("text").?.string;
    try std.testing.expectEqualStrings("visible plus the hidden tail", whole);
    const excerpt = shown.findEntry("t").?.messageContent().?.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.startsWith(u8, excerpt, "visible\n[..."));
}

test "B6-F4 canonical lines fit with one decoded copy and still reflect in-place edits" {
    const pi = session.pi_format;
    const alloc = std.testing.allocator;
    const text = try toolResult(alloc, 256 * 1024);
    defer alloc.free(text);
    const prefix = "\r\n{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"cwd\":\"old\"}\n\t\r\n" ++
        "{\"type\":\"future\",\"id\":\"a\",\"parentId\":null,\"payload\":\"";
    // The uppercase escape has the same length as the canonical lowercase
    // spelling. Only a byte comparison distinguishes them.
    const suffix = "\"}\n" ++
        "{\"type\":\"future\",\"id\":\"b\",\"parentId\":\"a\",\"x\":\"\\u000B\"}\n" ++
        "{\"type\":\"future\",\"id\":\"c\",\"parentId\":\"b\",\"d\":0,\"d\":1,\"n\":2.50e-3}\r\n \t\n";
    const raw = try std.mem.concat(alloc, u8, &.{ prefix, text, suffix });
    defer alloc.free(raw);
    const scratch = try alloc.dupe(u8, raw);
    defer alloc.free(scratch);
    const space = try alloc.alloc(u8, raw.len * 3 / 2);
    defer alloc.free(space);
    var fixed = std.heap.FixedBufferAllocator.init(space);
    var doc = try pi.parseSession(fixed.allocator(), scratch);
    defer doc.deinit();
    @memset(scratch, '?');
    const before = try pi.writeSessionAlloc(alloc, &doc);
    defer alloc.free(before);
    try std.testing.expectEqualStrings(raw, before);

    const payload = doc.findEntry("a").?.stringField("payload").?;
    @constCast(payload)[0] = '!';
    raw[prefix.len] = '!';
    const after = try pi.writeSessionAlloc(alloc, &doc);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(raw, after);
    doc.header.cwd = "typed";
    @memcpy(@constCast(doc.header_obj.?.get("cwd").?.string), "new");
    try std.testing.expectError(error.ConflictingSessionHeader, pi.writeSessionAlloc(alloc, &doc));
    try std.testing.expectError(error.TornSessionLine, pi.parseSession(alloc, raw[0 .. raw.len - 1]));
}

test "B6-F4 canonical blank tails stay with the source endpoint through edits and shallow views" {
    const pi = session.pi_format;
    const alloc = std.testing.allocator;
    const header = " \n{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"old\"}\n";
    const changed = " \n{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"new\"}\n";
    const first = "{\"type\":\"future\",\"id\":\"a\",\"parentId\":null}\n";
    const branch = "\t\r\n{\"type\":\"future\",\"id\":\"b\",\"parentId\":null,\"more\":{\"v\":1.00e-9}}\n";
    const tail = " \r\n\t\n";
    var doc = try pi.parseSession(alloc, header ++ first ++ branch ++ tail);
    defer doc.deinit();
    doc.header.timestamp = "new";
    const full = try pi.writeSessionAlloc(alloc, &doc);
    defer alloc.free(full);
    try std.testing.expectEqualStrings(changed ++ first ++ branch ++ tail, full);

    var view = doc;
    view.entries.items = doc.entries.items[0..1];
    const prefix = try pi.writeSessionAlloc(alloc, &view);
    defer alloc.free(prefix);
    try std.testing.expectEqualStrings(changed ++ first, prefix);
    view.entries.items = doc.entries.items[0..0];
    const head = try pi.writeSessionAlloc(alloc, &view);
    defer alloc.free(head);
    try std.testing.expectEqualStrings(changed, head);

    var empty = try pi.parseSession(alloc, header ++ tail);
    defer empty.deinit();
    empty.header.timestamp = "new";
    try session.document.appendEvents(&empty, &.{.{ .at_ms = 1, .data = .{ .text = .{ .text = "answer" } } }});
    const appended = try pi.writeSessionAlloc(alloc, &empty);
    defer alloc.free(appended);
    try std.testing.expect(std.mem.startsWith(u8, appended, changed ++ tail ++ "{\"type\":\"message\""));
}

test "B6-F4 revision check catches same-length edits beyond the first buffer with bounded scratch" {
    const document = @import("document.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try toolResult(alloc, 192 * 1024);
    defer alloc.free(text);
    const tail = "\"}}\n";
    const raw = try std.mem.concat(alloc, u8, &.{
        "{\"type\":\"session\",\"version\":3,\"id\":\"s\"}\n" ++
            "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":\"",
        text,
        tail,
    });
    defer alloc.free(raw);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var doc = try document.load(alloc, tmp.dir, "s");
    defer doc.deinit();

    // An independent save changes the final byte of the message, but neither
    // the file size nor any earlier chunk. A stale writer must leave it alone.
    const last = raw.len - tail.len - 1;
    raw[last] = '!';
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    var scratch: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    try std.testing.expectError(error.SessionChanged, document.save(fixed.allocator(), tmp.dir, "s", &doc));
    try std.testing.expectError(error.PathAlreadyExists, document.saveExclusive(fixed.allocator(), tmp.dir, "s", &doc));
    const after = try tmp.dir.readFileAlloc(iog.get(), "s.jsonl", alloc, .limited(raw.len + 1));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(raw, after);

    // Restoring the original must agree with the digest made at load time.
    raw[last] = text[text.len - 1];
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = raw });
    try document.save(alloc, tmp.dir, "s", &doc);
}

/// The tool results the session file holds.
fn countResults(alloc: std.mem.Allocator, dir: std.Io.Dir, sid: []const u8) !usize {
    var session_doc = try @import("document.zig").load(alloc, dir, sid);
    defer session_doc.deinit();
    var results: usize = 0;
    for (session_doc.entries.items) |*entry| {
        const role = entry.messageRole() orelse continue;
        if (std.mem.eql(u8, role, "toolResult")) results += 1;
    }
    return results;
}

test "SESSION-OOM: a long session publishes every record and its closing flush succeeds" {
    const alloc = std.testing.allocator;
    // The run's own allocator: an arena over a limited amount of memory. The
    // arena never gives memory back, so everything the store takes from it
    // stays for the rest of the run.
    var budget = Budget.init(alloc, 4 * 1024 * 1024);
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    const run_alloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var store = try fs_store.Store.init(.{
        .alloc = run_alloc,
        .dir = dir,
        .flush = .{ .always = {} },
        .dir_path = "sessions",
    });
    defer store.deinit();
    const session_store = store.sessionStore();

    try session_store.append("s1", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "run the tools" } } });

    // Twenty-four tool results of 8-25 KiB: a session of about three
    // quarters of a megabyte, the size the report names. Every result is a
    // boundary, so every result is a publish.
    const results = 24;
    for (0..results) |i| {
        const len = 8 * 1024 + (i % 18) * 1024;
        const output = try toolResult(alloc, len);
        defer alloc.free(output);
        try session_store.append("s1", .{
            .at_ms = @intCast(i + 2),
            .data = .{ .tool_result = .{ .id = "tc", .output = output, .is_err = false } },
        });
    }

    // The closing flush: the run publishes what is left before it ends.
    try store.flushAll();

    // Every record is on disk.
    try std.testing.expectEqual(@as(usize, results), try countResults(alloc, tmp.dir, "s1"));

    // The store's allocator kept the session's events, not a working set per
    // publish: the events of this session are about 400 KiB.
    try std.testing.expect(budget.peak < 2 * 1024 * 1024);
}

test "SESSION-OOM: a publish that fails names the file it could not write" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    // A working set that cannot be allocated: the publish fails the way a
    // machine that ran out of memory fails.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var store = try fs_store.Store.init(.{
        .alloc = alloc,
        .dir = dir,
        .flush = .{ .always = {} },
        .work = failing.allocator(),
        .dir_path = "sessions",
    });
    defer store.deinit();
    const session_store = store.sessionStore();

    try session_store.append("s1", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "hello" } } });
    try std.testing.expectError(error.OutOfMemory, store.wr.flushAll());
    // The failed publish names the file it could not write.
    const failed = (try store.failedFile(alloc)) orelse return error.TestUnexpectedResult;
    defer alloc.free(failed);
    try std.testing.expectEqualStrings("sessions/s1.jsonl", failed);
}
