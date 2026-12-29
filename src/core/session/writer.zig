//! JSONL session event writer with configurable flush policy.
const std = @import("std");
const iog = @import("iog");
const posix = std.posix;
const schema = @import("schema.zig");
const sid_path = @import("path.zig");
const fs_secure = @import("../fs_secure.zig");
const OhSnap = @import("ohsnap");
const document = @import("document.zig");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");

pub const Event = schema.Event;

/// A publication syncs its append or its replacement file before returning.
/// Buffered stores use every_n as their delta batch limit. The normal limit
/// is 256 events. Tool/message boundaries publish immediately under either policy.
pub const FlushPolicy = union(enum) {
    always: void,
    every_n: u32,
};

pub const Opts = struct {
    flush: FlushPolicy = .{ .always = {} },
    /// The allocator for input chunks, the Pi graph and new event batches.
    ///
    /// It has to give memory back. A caller's arena never does, and a flush
    /// that took its working set from one kept a whole session's worth of
    /// memory per flush: a long session ran out of memory, and the flush
    /// that closed it was the one that failed.
    work: std.mem.Allocator = std.heap.smp_allocator,
};

/// Safe to share between threads. The tools of one batch run in parallel and
/// some of them save a record of their own (`fetch_content` keeps its pages)
/// while the turn appends its events. A public call queues and publishes as one
/// step, so no call sees or drops what another one queued.
pub const Writer = struct {
    mu: std.Io.Mutex = .init,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    flush: FlushPolicy,
    /// The allocator the working set of a flush is taken from.
    work: std.mem.Allocator,
    sessions: std.StringHashMapUnmanaged(Pending) = .empty,
    /// The session whose last publish failed. An error that reaches the user
    /// has to name the file it could not write.
    failed: ?[]const u8 = null,

    const Pending = struct {
        events: std.ArrayListUnmanaged(Event) = .empty,

        fn deinit(self: *Pending, alloc: std.mem.Allocator) void {
            for (self.events.items) |event| event.free(alloc);
            self.events.deinit(alloc);
        }
    };

    pub fn init(alloc: std.mem.Allocator, dir: std.Io.Dir, opts: Opts) !Writer {
        switch (opts.flush) {
            .always => {},
            .every_n => |n| {
                if (n == 0) return error.InvalidFlushEvery;
            },
        }

        return .{
            .alloc = alloc,
            .dir = dir,
            .flush = opts.flush,
            .work = opts.work,
        };
    }

    /// Append a session-name event (`/name <name>`). The name is stored in
    /// the session log so it survives a restart and can be shown in
    /// `/session` and `/resume`. The event carries the name in the session
    /// event's name field, the same shape `--name` uses.
    pub fn appendName(self: *Writer, sid: []const u8, name: []const u8, at_ms: i64) !void {
        var ev = schema.nameEvent(name);
        ev.at_ms = at_ms;
        try self.append(sid, ev);
    }

    /// Append a model-attributed `usage` row (pi 1.4.0 `appendUsage`): usage that
    /// belongs to no transcript message, so it never reaches the model context.
    pub fn appendUsageEntry(self: *Writer, sid: []const u8, entry: schema.Event.UsageEntry, at_ms: i64) !void {
        try self.append(sid, .{ .at_ms = at_ms, .data = .{ .usage_entry = entry } });
    }

    /// Append a branch-local edit of an earlier model-visible entry (pi 1.4.0
    /// `appendContextEdit`). A null `content_json` omits the target from the model
    /// context; a value replaces only its content.
    pub fn appendContextEdit(self: *Writer, sid: []const u8, edit: schema.Event.ContextEdit, at_ms: i64) !void {
        try self.append(sid, .{ .at_ms = at_ms, .data = .{ .context_edit = edit } });
    }

    /// Append the event that records the session a fork came from. The
    /// session graph `/tree` shows is rebuilt from these events.
    pub fn appendParent(self: *Writer, sid: []const u8, parent: []const u8, at_ms: i64) !void {
        var ev = schema.parentEvent(parent);
        ev.at_ms = at_ms;
        try self.append(sid, ev);
    }

    pub fn append(self: *Writer, sid: []const u8, ev: Event) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (ev.custom != null or ev.publish_existing or ev.steering_prompt or ev.isBashExecution()) return self.appendImmediately(sid, ev);
        try self.queue(sid, ev);
        try self.flushLocked(sid);
    }

    /// Streaming stores batch deltas until a tool/message boundary. One flush
    /// reads and publishes the document once, instead of once per character.
    pub fn appendBuffered(self: *Writer, sid: []const u8, ev: Event) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (ev.custom != null or ev.publish_existing or ev.steering_prompt or ev.isBashExecution()) return self.appendImmediately(sid, ev);
        if (ev.data == .prompt) try self.flushLocked(sid);
        try self.queue(sid, ev);
        const item = self.sessions.get(sid).?;
        const boundary = switch (ev.data) {
            // `.err` is not a boundary: the stop that ends the same response follows it, and
            // publishing them apart made two assistant entries for one failed response (D14).
            .stop, .tool_call, .tool_result, .noop => true,
            else => false,
        };
        const limit: usize = switch (self.flush) {
            .always => 256,
            .every_n => |n| n,
        };
        if (boundary or item.events.items.len >= limit) try self.flushLocked(sid);
    }

    /// A caller commits a control change or retires a steering prompt only
    /// after this returns. Remove a rejected entry from the retry buffer.
    fn appendImmediately(self: *Writer, sid: []const u8, ev: Event) !void {
        const prior_len = if (self.sessions.get(sid)) |pending| pending.events.items.len else 0;
        try self.queue(sid, ev);
        self.flushLocked(sid) catch |err| {
            const pending = self.sessions.getPtr(sid).?;
            for (pending.events.items[prior_len..]) |event| event.free(self.alloc);
            pending.events.shrinkRetainingCapacity(prior_len);
            return err;
        };
    }

    fn queue(self: *Writer, sid: []const u8, ev: Event) !void {
        try sid_path.validateSid(sid);
        // Permanent embedded-JSON refusals must not enter the retry queue.
        // Leave already queued valid events intact for a subsequent flush.
        try interop.validateEventJson(ev);
        const item = try self.sessions.getOrPut(self.alloc, sid);
        if (!item.found_existing) {
            errdefer _ = self.sessions.remove(sid);
            item.key_ptr.* = try self.alloc.dupe(u8, sid);
            item.value_ptr.* = .{};
        }
        const copy = try ev.dupe(self.alloc);
        errdefer copy.free(self.alloc);
        try item.value_ptr.events.append(self.alloc, copy);
    }

    pub fn flushSid(self: *Writer, sid: []const u8) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.flushLocked(sid);
    }

    fn flushLocked(self: *Writer, sid: []const u8) !void {
        const item = self.sessions.getPtr(sid) orelse return;
        if (item.events.items.len == 0) return;
        // Ordinary flushes retain only the Pi graph, the current batch and
        // bounded input buffers. Release them together on success or failure.
        var work = std.heap.ArenaAllocator.init(self.work);
        defer work.deinit();
        self.publish(sid, item, work.allocator()) catch |err| {
            self.failed = self.sessions.getKey(sid);
            return err;
        };
        self.failed = null;
    }

    fn publish(self: *Writer, sid: []const u8, item: *Pending, work: std.mem.Allocator) !void {
        if (!try document.publishEvents(work, self.work, self.dir, sid, item.events.items)) return;
        item.deinit(self.alloc);
        item.* = .{};
    }

    /// Publish every queued event of every session: a response that never got a stop (a crash
    /// of the provider, a shutdown mid-stream) is still part of the session (D14).
    pub fn flushAll(self: *Writer) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var it = self.sessions.iterator();
        while (it.next()) |item| try self.flushLocked(item.key_ptr.*);
    }

    /// Copies of the shell commands still queued for a session, owned by `alloc`.
    pub fn queuedShell(self: *Writer, alloc: std.mem.Allocator, sid: []const u8) ![]Event {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        const pending = self.sessions.get(sid) orelse return &.{};
        var events: std.ArrayList(Event) = .empty;
        errdefer {
            for (events.items) |event| event.free(alloc);
            events.deinit(alloc);
        }
        for (pending.events.items) |event| {
            if (!event.isBashExecution()) continue;
            try events.ensureUnusedCapacity(alloc, 1);
            events.appendAssumeCapacity(try event.dupe(alloc));
        }
        return events.toOwnedSlice(alloc);
    }

    pub fn deinit(self: *Writer) void {
        var it = self.sessions.iterator();
        while (it.next()) |item| {
            self.alloc.free(item.key_ptr.*);
            item.value_ptr.deinit(self.alloc);
        }
        self.sessions.deinit(self.alloc);
        self.* = undefined;
    }
};

test "PZZ parallel tools save to one session without losing or tearing a record" {
    const alloc = std.testing.allocator;
    const Saver = struct {
        wr: *Writer,
        go: *std.atomic.Value(bool),
        n: usize,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            for (0..per_thread) |i| self.save(i) catch |err| {
                self.err = err;
                return;
            };
        }

        // What `fetch_content` does beside the turn that called it.
        fn save(self: *@This(), i: usize) !void {
            var buf: [48]u8 = undefined;
            const data = try std.fmt.bufPrint(&buf, "{{\"id\":\"{d}-{d}\"}}", .{ self.n, i });
            const ev: Event = .{ .custom = &.{.{ .custom_type = "web-search-results", .data_json = data }} };
            if (self.n % 2 == 0) try self.wr.appendBuffered("s", ev) else try self.wr.append("s", ev);
        }
        const per_thread = 12;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    try wr.append("s", .{ .data = .{ .text = .{ .text = "baseline" } } });
    try wr.append("s", .{ .data = .{ .stop = .{ .reason = .done } } });

    var go = std.atomic.Value(bool).init(false);
    var savers: [4]Saver = undefined;
    var threads: [savers.len]std.Thread = undefined;
    for (&savers, &threads, 0..) |*saver, *thread, n| {
        saver.* = .{ .wr = &wr, .go = &go, .n = n };
        thread.* = try std.Thread.spawn(.{}, Saver.run, .{saver});
    }
    go.store(true, .release);
    for (threads) |thread| thread.join();
    for (savers) |saver| if (saver.err) |err| return err;

    var saved = try pi.readSessionFile(alloc, tmp.dir, "s.jsonl");
    defer saved.deinit();
    var records: usize = 0;
    for (saved.entries.items) |entry| {
        if (std.mem.eql(u8, entry.customType() orelse "", "web-search-results")) records += 1;
    }
    try std.testing.expectEqual(savers.len * Saver.per_thread, records);
}

test "plan publication failure cannot persist a rejected queued transition later" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |buffered| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var writer = try Writer.init(alloc, tmp.dir, .{});
        defer writer.deinit();
        try writer.append("s1", .{ .data = .{ .text = .{ .text = "baseline" } } });
        try writer.append("s1", .{ .data = .{ .stop = .{ .reason = .done } } });
        try tmp.dir.rename("s1.jsonl", tmp.dir, "kept.jsonl", iog.get());
        try tmp.dir.createDir(iog.get(), "s1.jsonl", .default_dir);
        const event: Event = .{ .custom = &.{.{ .custom_type = "pi-plan", .data_json = "{\"mode\":\"plan\",\"steps\":[]}" }} };
        const rejected = if (buffered) writer.appendBuffered("s1", event) else writer.append("s1", event);
        if (rejected) |_| return error.ExpectedPublicationFailure else |_| {}
        try tmp.dir.deleteDir(iog.get(), "s1.jsonl");
        try tmp.dir.rename("kept.jsonl", tmp.dir, "s1.jsonl", iog.get());
        try writer.append("s1", .{ .data = .{ .prompt = .{ .text = "after" } } });
        var saved = try pi.readSessionFile(alloc, tmp.dir, "s1.jsonl");
        defer saved.deinit();
        for (saved.entries.items) |entry| {
            try std.testing.expect(!std.mem.eql(u8, entry.customType() orelse "", "pi-plan"));
        }
    }
}

test "PZZ RPC history rejected renames cannot be acknowledged or published by a later flush" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |buffered| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var writer = try Writer.init(a, tmp.dir, .{});
        defer writer.deinit();
        try document.ensureStarted(a, tmp.dir, "rename");
        try writer.appendBuffered("rename", schema.renameEvent("original", 42));
        try tmp.dir.rename("rename.jsonl", tmp.dir, "kept.jsonl", iog.get());
        const change = schema.renameEvent("unsaved", 43);
        try std.testing.expectError(error.SessionChanged, if (buffered) writer.appendBuffered("rename", change) else writer.append("rename", change));
        try std.testing.expectEqual(@as(usize, 0), writer.sessions.get("rename").?.events.items.len);
        try tmp.dir.rename("kept.jsonl", tmp.dir, "rename.jsonl", iog.get());
        try writer.flushAll();
        var session = try document.load(a, tmp.dir, "rename");
        defer session.deinit();
        var count: usize = 0;
        for (session.entries.items) |*entry| if (entry.kind == .session_info) {
            try std.testing.expectEqualStrings("original", entry.sessionName().?);
            count += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), count);
    }
}

test "PZZ tool steering publishes before requesting the next response and rolls back failed prompts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    try wr.appendBuffered("turn", .{ .data = .{ .text = .{ .text = "answer" } } });
    try wr.appendBuffered("turn", .{ .data = .{ .stop = .{ .reason = .done } } });
    try wr.appendBuffered("turn", .{ .steering_prompt = true, .data = .{ .prompt = .{ .text = "redirect" } } });
    {
        var reader = try @import("reader.zig").ReplayReader.init(alloc, tmp.dir, "turn", .{});
        defer reader.deinit();
        _ = try reader.next();
        _ = try reader.next();
        const saved = try reader.next() orelse return error.MissingSteeringPrompt;
        try std.testing.expectEqualStrings("redirect", saved.data.prompt.text);
        try std.testing.expect(!saved.steering_prompt);
    }
    try tmp.dir.rename("turn.jsonl", tmp.dir, "kept.jsonl", iog.get());
    const missing: Event = .{ .steering_prompt = true, .data = .{ .prompt = .{ .text = "missing" } } };
    try std.testing.expectError(error.SessionChanged, wr.appendBuffered("turn", missing));
    try std.testing.expectError(error.SessionChanged, wr.append("turn", missing));
    try std.testing.expectEqual(@as(usize, 0), wr.sessions.get("turn").?.events.items.len);
    try tmp.dir.createDir(iog.get(), "turn.jsonl", .default_dir);
    const rejected = wr.appendBuffered("turn", .{ .steering_prompt = true, .data = .{ .prompt = .{ .text = "rejected" } } });
    if (rejected) |_| return error.ExpectedPublicationFailure else |_| {
        try std.testing.expectEqual(@as(usize, 0), wr.sessions.get("turn").?.events.items.len);
    }
    try tmp.dir.deleteDir(iog.get(), "turn.jsonl");
    try tmp.dir.rename("kept.jsonl", tmp.dir, "turn.jsonl", iog.get());
    try wr.flushAll();
    var reader = try @import("reader.zig").ReplayReader.init(alloc, tmp.dir, "turn", .{});
    defer reader.deinit();
    var prompts: usize = 0;
    while (try reader.next()) |event| if (event.data == .prompt) {
        try std.testing.expectEqualStrings("redirect", event.data.prompt.text);
        prompts += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), prompts);
}

test "B6-F4 publish releases the input file outside the document arena and retries a failed read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    const text = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(text);
    @memset(text, 'x');
    try wr.appendBuffered("s", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = text } } });
    try wr.appendBuffered("s", .{ .at_ms = 2, .data = .{ .text = .{ .text = "answer" } } });
    try wr.appendBuffered("s", .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } });

    try wr.queue("s", schema.renameEvent("renamed", 4));
    const item = wr.sessions.getPtr("s").?;
    var document_arena = std.heap.ArenaAllocator.init(alloc);
    defer document_arena.deinit();
    const arena = document_arena.allocator();
    var input = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    wr.work = input.allocator();
    try std.testing.expectError(error.OutOfMemory, wr.publish("s", item, arena));
    try std.testing.expectEqual(@as(usize, 1), item.events.items.len);

    input = std.testing.FailingAllocator.init(alloc, .{});
    try wr.publish("s", item, arena);
    try std.testing.expect(input.allocated_bytes >= text.len);
    try std.testing.expectEqual(input.allocated_bytes, input.freed_bytes);
    try std.testing.expectEqual(@as(usize, 0), item.events.items.len);
    var session = try document.load(alloc, tmp.dir, "s");
    defer session.deinit();
    var names: usize = 0;
    for (session.entries.items) |*entry| if (entry.kind == .session_info) {
        const name = entry.sessionName() orelse return error.MissingSessionName;
        try std.testing.expectEqualStrings("renamed", name);
        names += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), names);
    var replay = try @import("reader.zig").ReplayReader.init(alloc, tmp.dir, "s", .{});
    defer replay.deinit();
    try std.testing.expectEqualStrings(text, (try replay.next()).?.data.prompt.text);
    try std.testing.expectEqualStrings("answer", (try replay.next()).?.data.text.text);
}

test "canonical writer withholds unanswered prompts and batches streamed deltas" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    try wr.appendBuffered("s", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "hello" } } });
    try std.testing.expectError(error.FileNotFound, document.load(alloc, tmp.dir, "s"));
    for (0..20) |_| try wr.appendBuffered("s", .{ .at_ms = 2, .data = .{ .text = .{ .text = "x" } } });
    try std.testing.expectError(error.FileNotFound, document.load(alloc, tmp.dir, "s"));
    try wr.appendBuffered("s", .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } });
    var rdr = try @import("reader.zig").ReplayReader.init(alloc, tmp.dir, "s", .{});
    defer rdr.deinit();
    try std.testing.expectEqualStrings("hello", (try rdr.next()).?.data.prompt.text);
    for (0..20) |_| try std.testing.expectEqualStrings("x", (try rdr.next()).?.data.text.text);
    try std.testing.expectEqual(schema.Event.StopReason.done, (try rdr.next()).?.data.stop.reason);
    try std.testing.expect((try rdr.next()) == null);
}

test "canonical writer keeps assistant blocks and late usage in one Pi message" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    try wr.appendBuffered("s", .{ .data = .{ .prompt = .{ .text = "inspect" } } });
    try wr.appendBuffered("s", .{ .data = .{ .text = .{ .text = "checking" } } });
    try wr.appendBuffered("s", .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = "{}" } } });
    try wr.appendBuffered("s", .{ .data = .{ .tool_result = .{ .id = "tc", .output = "done" } } });
    try wr.appendBuffered("s", .{ .data = .{ .usage = .{ .in_tok = 12, .out_tok = 3, .tot_tok = 15 } } });
    try wr.appendBuffered("s", .{ .data = .{ .stop = .{ .reason = .tool } } });
    var doc = try document.load(alloc, tmp.dir, "s");
    defer doc.deinit();
    var assistants: usize = 0;
    var result_name: ?[]const u8 = null;
    for (doc.entries.items) |entry| {
        const role = entry.messageRole() orelse continue;
        if (std.mem.eql(u8, role, "assistant")) {
            assistants += 1;
            const message = entry.messageObject().?;
            try std.testing.expect(message.contains("usage"));
            try std.testing.expectEqualStrings("toolUse", message.get("stopReason").?.string);
        }
        if (std.mem.eql(u8, role, "toolResult")) result_name = entry.messageObject().?.get("toolName").?.string;
    }
    try std.testing.expectEqual(@as(usize, 1), assistants);
    try std.testing.expectEqualStrings("bash", result_name.?);
}

test "session depth: rejected embedded details do not poison either writer append queue" {
    const alloc = std.testing.allocator;
    const fixture = @import("depth_fixture.zig");
    for (fixture.levels) |levels| {
        const deep = try fixture.nested(alloc, levels);
        defer alloc.free(deep);
        for ([_]bool{ false, true }) |buffered| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var wr = try Writer.init(alloc, tmp.dir, .{});
            defer wr.deinit();
            try wr.append("s", .{ .data = .{ .text = .{ .text = "baseline" } } });
            try wr.append("s", .{ .data = .{ .stop = .{ .reason = .done } } });
            try wr.appendBuffered("s", .{ .data = .{ .text = .{ .text = "queued" } } });
            const before = try tmp.dir.readFileAlloc(iog.get(), "s.jsonl", alloc, .limited(pi.max_session_bytes));
            defer alloc.free(before);
            const rejected: Event = .{ .data = .{ .tool_result = .{ .id = "tc", .output = "rejected", .details_json = deep } } };
            try std.testing.expectError(error.SessionJsonDepthExceeded, if (buffered) wr.appendBuffered("s", rejected) else wr.append("s", rejected));
            const after = try tmp.dir.readFileAlloc(iog.get(), "s.jsonl", alloc, .limited(pi.max_session_bytes));
            defer alloc.free(after);
            try std.testing.expect(std.mem.eql(u8, before, after));
            try wr.appendBuffered("s", .{ .data = .{ .stop = .{ .reason = .done } } });
            try wr.append("s", .{ .data = .{ .text = .{ .text = "after" } } });
            var doc = try document.load(alloc, tmp.dir, "s");
            defer doc.deinit();
            const events = try @import("pi_interop.zig").importEvents(alloc, &doc);
            defer @import("pi_interop.zig").freeEvents(alloc, events);
            var text: std.Io.Writer.Allocating = .init(alloc);
            defer text.deinit();
            for (events) |event| switch (event.data) {
                .text => |value| try text.writer.print("{s};", .{value.text}),
                .stop => {},
                else => return error.TestUnexpectedResult,
            };
            try (OhSnap{}).snap(@src(),
                \\[]u8
                \\  "baseline;queued;after;"
            ).expectEqual(text.written());
        }
    }
}

test "session depth: unrepresentable usage is refused at queue time and never poisons the session" {
    const alloc = std.testing.allocator;
    const api = @import("../providers/api.zig");
    const bad_assistant: api.PiAssistant = .{ .api = "api", .provider = "provider", .model = "model", .content = &.{.{ .text = "bad" }}, .stop_reason = .done, .usage = .{ .in_tok = std.math.maxInt(u64) } };
    const bad_events = [_]Event{
        .{ .data = .{ .usage = .{ .in_tok = std.math.maxInt(u64) } } },
        .{ .data = .{ .usage = .{ .tot_tok = std.math.maxInt(u64) } } },
        .{ .data = .{ .noop = {} }, .pi_assistant = &bad_assistant },
    };
    for (bad_events) |rejected| for ([_]bool{ false, true }) |buffered| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var wr = try Writer.init(alloc, tmp.dir, .{});
        defer wr.deinit();
        try wr.appendBuffered("s", .{ .data = .{ .text = .{ .text = "queued" } } });
        const queued = wr.sessions.get("s").?.events.items.len;
        try std.testing.expectError(error.InvalidUsage, if (buffered) wr.appendBuffered("s", rejected) else wr.append("s", rejected));
        // Nothing entered the retry queue.
        try std.testing.expectEqual(queued, wr.sessions.get("s").?.events.items.len);
        // A following valid event for the SAME session flushes and persists.
        try wr.append("s", .{ .data = .{ .stop = .{ .reason = .done } } });
        try std.testing.expectEqual(@as(usize, 0), wr.sessions.get("s").?.events.items.len);
        var doc = try document.load(alloc, tmp.dir, "s");
        defer doc.deinit();
        const events = try interop.importEvents(alloc, &doc);
        defer interop.freeEvents(alloc, events);
        var texts: usize = 0;
        for (events) |event| if (event.data == .text) {
            try std.testing.expectEqualStrings("queued", event.data.text.text);
            texts += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), texts);
    };
}

test "session depth: live writer preserves 100000-level tool arguments as text" {
    const alloc = std.testing.allocator;
    const args = try @import("depth_fixture.zig").nested(alloc, 100_000);
    defer alloc.free(args);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    try wr.appendBuffered("s", .{ .data = .{ .prompt = .{ .text = "inspect" } } });
    try wr.appendBuffered("s", .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } });
    var doc = try document.load(alloc, tmp.dir, "s");
    defer doc.deinit();
    for (doc.entries.items) |entry| {
        const blocks = entry.messageContent() orelse continue;
        for (blocks.items) |block| {
            const stored = block.object.get("arguments") orelse continue;
            try std.testing.expect(stored == .string);
            try std.testing.expect(std.mem.eql(u8, args, stored.string));
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "canonical stopped empty assistant is a first reply as in Pi" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wr = try Writer.init(alloc, tmp.dir, .{});
    defer wr.deinit();
    try wr.appendBuffered("s", .{ .data = .{ .prompt = .{ .text = "hello" } } });
    try wr.appendBuffered("s", .{ .data = .{ .stop = .{ .reason = .canceled } } });
    var doc = try document.load(alloc, tmp.dir, "s");
    defer doc.deinit();
    try std.testing.expect(pi.hasAssistant(&doc));
}

test "jsonl append preserves event order" {
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{ .always = {} },
    });
    defer writer.deinit();

    try writer.append("s1", .{
        .at_ms = 1,
        .data = .{ .prompt = .{ .text = "alpha" } },
    });
    try writer.append("s1", .{
        .at_ms = 2,
        .data = .{ .text = .{ .text = "beta" } },
    });
    try writer.append("s1", .{
        .at_ms = 3,
        .data = .{ .err = .{ .text = "gamma" } },
    });

    const raw = try tmp.dir.readFileAlloc(iog.get(), "s1.jsonl", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(raw);

    var rows = std.ArrayListUnmanaged(schema.Event).empty;
    defer {
        for (rows.items) |row| row.free(std.testing.allocator);
        rows.deinit(std.testing.allocator);
    }

    var doc = try pi.parseSession(std.testing.allocator, raw);
    defer doc.deinit();
    const projected = try @import("pi_interop.zig").importEvents(std.testing.allocator, &doc);
    defer @import("pi_interop.zig").freeEvents(std.testing.allocator, projected);
    for (projected) |event| try rows.append(std.testing.allocator, try event.dupe(std.testing.allocator));

    try oh.snap(@src(),
        \\[]core.session.schema.Event
        \\  [0]: core.session.schema.Event
        \\    .version: u16 = 1
        \\    .at_ms: i64 = 1
        \\    .name: ?[]const u8
        \\      null
        \\    .parent: ?[]const u8
        \\      null
        \\    .state: ?core.session.schema.Event.State
        \\      null
        \\    .custom: ?[]const core.session.schema.Event.Custom
        \\      null
        \\    .data: core.session.schema.Event.Data
        \\      .prompt: core.session.schema.Event.Text
        \\        .text: []const u8
        \\          "alpha"
        \\        .images: ?[]const core.providers.api.ImagePart
        \\          null
        \\    .pi_assistant: ?*const core.providers.api.PiAssistant
        \\      null
        \\    .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\      null
        \\    .pi_response_pending: bool = false
        \\    .pi_message_time: core.session.schema.Event.MessageTime
        \\      .native: void = void
        \\    .pi_entry_epoch: bool = false
        \\    .pi_assistant_end: bool = false
        \\    .steering_prompt: bool = false
        \\    .publish_existing: bool = false
        \\  [1]: core.session.schema.Event
        \\    .version: u16 = 1
        \\    .at_ms: i64 = 2
        \\    .name: ?[]const u8
        \\      null
        \\    .parent: ?[]const u8
        \\      null
        \\    .state: ?core.session.schema.Event.State
        \\      null
        \\    .custom: ?[]const core.session.schema.Event.Custom
        \\      null
        \\    .data: core.session.schema.Event.Data
        \\      .text: core.session.schema.Event.Text
        \\        .text: []const u8
        \\          "beta"
        \\        .images: ?[]const core.providers.api.ImagePart
        \\          null
        \\    .pi_assistant: ?*const core.providers.api.PiAssistant
        \\      null
        \\    .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\      null
        \\    .pi_response_pending: bool = false
        \\    .pi_message_time: core.session.schema.Event.MessageTime
        \\      .native: void = void
        \\    .pi_entry_epoch: bool = false
        \\    .pi_assistant_end: bool = false
        \\    .steering_prompt: bool = false
        \\    .publish_existing: bool = false
        \\  [2]: core.session.schema.Event
        \\    .version: u16 = 1
        \\    .at_ms: i64 = 3
        \\    .name: ?[]const u8
        \\      null
        \\    .parent: ?[]const u8
        \\      null
        \\    .state: ?core.session.schema.Event.State
        \\      null
        \\    .custom: ?[]const core.session.schema.Event.Custom
        \\      null
        \\    .data: core.session.schema.Event.Data
        \\      .err: core.session.schema.Event.Text
        \\        .text: []const u8
        \\          "gamma"
        \\        .images: ?[]const core.providers.api.ImagePart
        \\          null
        \\    .pi_assistant: ?*const core.providers.api.PiAssistant
        \\      null
        \\    .pi_owner: ?*core.providers.api.OwnedPiAssistant
        \\      null
        \\    .pi_response_pending: bool = false
        \\    .pi_message_time: core.session.schema.Event.MessageTime
        \\      .native: void = void
        \\    .pi_entry_epoch: bool = false
        \\    .pi_assistant_end: bool = false
        \\    .steering_prompt: bool = false
        \\    .publish_existing: bool = false
    ).expectEqual(rows.items);
    if (@import("builtin").os.tag != .windows) {
        const st = try tmp.dir.statFile(iog.get(), "s1.jsonl", .{});
        try std.testing.expectEqual(@as(u32, fs_secure.file_mode), @as(u32, @intCast(@backingInt(st.permissions))) & 0o777);
    }
}

test "writer rejects invalid flush policy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.InvalidFlushEvery,
        Writer.init(std.testing.allocator, tmp.dir, .{
            .flush = .{ .every_n = 0 },
        }),
    );
}

test "writer rejects invalid session id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try Writer.init(std.testing.allocator, tmp.dir, .{
        .flush = .{ .every_n = 2 },
    });
    defer writer.deinit();

    try std.testing.expectError(error.InvalidSessionId, writer.append("", .{}));
    try std.testing.expectError(error.InvalidSessionId, writer.append("a/b", .{}));
}
