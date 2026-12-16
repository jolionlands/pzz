//! Filesystem-backed session store.
const std = @import("std");
const iog = @import("iog");
const session = @import("../session.zig");
const writer = @import("writer.zig");
const reader = @import("reader.zig");
const path = @import("path.zig");

pub const Store = struct {
    session_store: session.SessionStore = .{ .vt = &store_vt },
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    /// The path the session directory was opened from. A failed publish names
    /// the file it could not write.
    dir_path: ?[]const u8,
    wr: writer.Writer,
    replay_alloc: std.mem.Allocator,
    replay_opts: reader.Opts,
    /// A publish failed and the caller that published has seen it.
    known_failure: bool = false,

    pub const Init = struct {
        alloc: std.mem.Allocator,
        dir: std.Io.Dir,
        flush: writer.FlushPolicy = .{ .always = {} },
        replay: reader.Opts = .{},
        /// The allocator for a publish or replay. It must release memory
        /// when the flush ends or the last borrowed replay event expires.
        work: std.mem.Allocator = std.heap.smp_allocator,
        /// Optional backing for the file, decoded document and model event
        /// arenas. Their pages can be returned at three different times.
        document_work: ?std.mem.Allocator = null,
        /// The path the session directory was opened from, for the messages
        /// that name a file.
        dir_path: ?[]const u8 = null,
    };

    pub fn init(cfg: Init) !Store {
        const wr = try writer.Writer.init(cfg.alloc, cfg.dir, .{
            .flush = cfg.flush,
            .work = cfg.document_work orelse cfg.work,
        });
        return .{
            .alloc = cfg.alloc,
            .dir = cfg.dir,
            .dir_path = cfg.dir_path,
            .wr = wr,
            .replay_alloc = cfg.work,
            .replay_opts = cfg.replay,
        };
    }

    pub fn sessionStore(self: *Store) *session.SessionStore {
        return &self.session_store;
    }

    fn append(self: *Store, sid: []const u8, ev: session.Event) !void {
        try self.wr.appendBuffered(sid, ev);
    }

    fn replay(self: *Store, sid: []const u8) !*session.Reader {
        return self.openReplay(sid, .model);
    }

    fn openReplay(self: *Store, sid: []const u8, mode: enum { model, view }) !*session.Reader {
        try self.wr.flushSid(sid);
        // The run's allocator can be an arena. Neither the temporary document
        // nor the reader's events should accumulate across prompts in it.
        const work = self.replay_alloc;
        const owned = try work.create(OwnedReplay);
        errdefer work.destroy(owned);
        // The allocator stored by ReplayReader must keep the same address
        // until its last borrowed event expires. Views still release their
        // untrimmed inputs as soon as display.load has shortened them.
        owned.* = .{ .alloc = work, .rdr = undefined, .model_events = .init(self.wr.work) };
        errdefer owned.model_events.deinit();
        const events = if (mode == .model) owned.model_events.allocator() else work;
        const result = switch (mode) {
            .model => reader.ReplayReader.initForStore(events, self.wr.work, self.dir, sid, self.replay_opts),
            .view => reader.ReplayReader.initView(work, self.dir, sid, self.replay_opts),
        };
        owned.rdr = result catch |err| switch (err) {
            error.FileNotFound => try self.pendingShell(sid, events),
            else => return err,
        };
        return &owned.reader;
    }

    // Pi defers creation until a user or assistant message. A shell
    // command can precede the very first prompt. Take an owned snapshot
    // because appending that prompt can release the pending events.
    fn pendingShell(self: *Store, sid: []const u8, alloc: std.mem.Allocator) !reader.ReplayReader {
        const pending = self.wr.sessions.get(sid) orelse return error.FileNotFound;
        var events: std.ArrayList(session.Event) = .empty;
        errdefer {
            for (events.items) |event| event.free(alloc);
            events.deinit(alloc);
        }
        for (pending.events.items) |event| {
            if (!event.isBashExecution()) continue;
            try events.ensureUnusedCapacity(alloc, 1);
            events.appendAssumeCapacity(try event.dupe(alloc));
        }
        if (events.items.len == 0) return error.FileNotFound;
        return .{ .alloc = alloc, .events = try events.toOwnedSlice(alloc) };
    }

    fn replayViewFn(ss: *session.SessionStore, sid: []const u8) anyerror!*session.Reader {
        const self: *Store = @fieldParentPtr("session_store", ss);
        return self.openReplay(sid, .view);
    }

    fn deinitStore(self: *Store) void {
        self.deinit();
    }

    /// Publish every queued event of every session.
    ///
    /// A failure names the file it could not write: the records published
    /// before it stay on disk, and the caller decides what a failed run
    /// reports.
    pub fn flushAll(self: *Store) !void {
        self.wr.flushAll() catch |err| {
            self.known_failure = true;
            return err;
        };
    }

    /// The file of the session whose last publish failed, or null when every
    /// session was published.
    pub fn failedFile(self: *Store, alloc: std.mem.Allocator) !?[]u8 {
        const sid = self.wr.failed orelse return null;
        return try sessionFileAlloc(alloc, self.dir_path, sid);
    }

    pub fn deinit(self: *Store) void {
        // A close cannot return an error: report a failed publish instead of
        // dropping it silently. A caller that published already knows.
        self.wr.flushAll() catch |err| {
            if (self.known_failure) return;
            const file = self.failedFile(self.alloc) catch null;
            defer if (file) |name| self.alloc.free(name);
            std.log.warn("session store: could not publish {s}: {s}", .{ file orelse "the session", @errorName(err) });
        };
        self.wr.deinit();
        self.dir.close(iog.get());
        self.* = undefined;
    }
};

const store_vt: session.SessionStore.Vt = blk: {
    const bound = session.SessionStore.Bind(Store, Store.append, Store.replay, Store.deinitStore).vt;
    break :blk .{ .append = bound.append, .replay = bound.replay, .deinit = bound.deinit, .replay_view = Store.replayViewFn };
};

/// The file a session's records live in, the way a failure names it.
pub fn sessionFileAlloc(alloc: std.mem.Allocator, dir_path: ?[]const u8, sid: []const u8) ![]u8 {
    const name = try path.sidJsonlAlloc(alloc, sid);
    defer alloc.free(name);
    const dir = dir_path orelse return alloc.dupe(u8, name);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
}

const OwnedReplay = struct {
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), @This().next, @This().deinit).vt },
    alloc: std.mem.Allocator,
    rdr: reader.ReplayReader,
    model_events: std.heap.ArenaAllocator,

    fn next(self: *OwnedReplay) !?session.Event {
        return self.rdr.next();
    }

    fn deinit(self: *OwnedReplay) void {
        self.rdr.deinit();
        self.model_events.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

test "fs store append and replay roundtrip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs_store = try Store.init(.{
        .alloc = std.testing.allocator,
        .dir = dir,
    });
    defer fs_store.deinit();

    const store = fs_store.sessionStore();
    try store.append("s1", .{
        .at_ms = 10,
        .data = .{ .prompt = .{ .text = "hi" } },
    });
    try store.append("s1", .{
        .at_ms = 11,
        .data = .{ .text = .{ .text = "hello" } },
    });

    const rdr = try store.replay("s1");
    defer rdr.deinit();

    const ev0 = (try rdr.next()) orelse return error.TestUnexpectedResult;
    switch (ev0.data) {
        .prompt => |v| try std.testing.expectEqualStrings("hi", v.text),
        else => return error.TestUnexpectedResult,
    }

    const ev1 = (try rdr.next()) orelse return error.TestUnexpectedResult;
    switch (ev1.data) {
        .text => |v| try std.testing.expectEqualStrings("hello", v.text),
        else => return error.TestUnexpectedResult,
    }

    try std.testing.expect((try rdr.next()) == null);
}

test "session depth: duplicate-key arguments allow later append and store replay" {
    const alloc = std.testing.allocator;
    const args = "{\"x\":1,\"x\":2}";
    var report: std.Io.Writer.Allocating = .init(alloc);
    defer report.deinit();
    for ([_]bool{ false, true }) |buffered| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fs = try Store.init(.{ .alloc = alloc, .dir = try tmp.dir.openDir(iog.get(), ".", .{}) });
        defer fs.deinit();
        const store = fs.sessionStore();
        try store.append("s", .{ .data = .{ .text = .{ .text = "before" } } });
        const call: session.Event = .{ .data = .{ .tool_call = .{ .id = "tc", .name = "bash", .args = args } } };
        if (buffered) try store.append("s", call) else try fs.wr.append("s", call);
        try store.append("s", .{ .data = .{ .text = .{ .text = "after" } } });
        const replay = try store.replay("s"); // Flush the valid follow-on append too.
        defer replay.deinit();
        var text: std.Io.Writer.Allocating = .init(alloc);
        defer text.deinit();
        var calls: usize = 0;
        while (try replay.next()) |event| switch (event.data) {
            .text => |value| try text.writer.print("{s};", .{value.text}),
            .tool_call => |value| {
                try std.testing.expect(std.mem.eql(u8, args, value.args));
                calls += 1;
            },
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 1), calls);
        // Native side records keep exact arguments; ordinary Pi fields must
        // independently hold the parsed last value, not a quoted raw fallback.
        var doc = try @import("document.zig").load(alloc, tmp.dir, "s");
        defer doc.deinit();
        var stored: usize = 0;
        for (doc.entries.items) |entry| {
            const content = entry.messageContent() orelse continue;
            for (content.items) |block| {
                if (block != .object) continue;
                const arguments = block.object.get("arguments") orelse continue;
                const raw = try std.json.Stringify.valueAlloc(alloc, arguments, .{});
                defer alloc.free(raw);
                try report.writer.print("{s}:{s}:{s}|", .{ if (buffered) "buffered" else "append", raw, text.written() });
                stored += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), stored);
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "append:{"x":2}:before;after;|buffered:{"x":2}:before;after;|"
    ).expectEqual(report.written());
}

test "fs store replay missing sid returns file-not-found error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs_store = try Store.init(.{
        .alloc = std.testing.allocator,
        .dir = dir,
    });
    defer fs_store.deinit();

    const store = fs_store.sessionStore();
    try std.testing.expectError(error.FileNotFound, store.replay("missing"));
}

test "FSSTORE-VIEW a view replay shortens a big tool result; the model's replay keeps it whole" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var fs_store = try Store.init(.{ .alloc = alloc, .dir = dir });
    defer fs_store.deinit();
    const store = fs_store.sessionStore();
    const big = try alloc.alloc(u8, 300 * 1024);
    defer alloc.free(big);
    @memset(big, 'x');
    try store.append("s1", .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "run it" } } });
    try store.append("s1", .{ .at_ms = 2, .data = .{ .tool_call = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"ls\"}" } } });
    try store.append("s1", .{ .at_ms = 3, .data = .{ .tool_result = .{ .id = "c1", .output = big } } });
    try store.append("s1", .{ .at_ms = 4, .data = .{ .text = .{ .text = "done" } } });

    var whole = try store.replay("s1");
    defer whole.deinit();
    var view = try store.replayView("s1");
    defer view.deinit();
    var seen: usize = 0;
    while (try whole.next()) |a| {
        const b = (try view.next()) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(std.meta.activeTag(a.data), std.meta.activeTag(b.data));
        if (a.data == .tool_result) {
            try std.testing.expectEqual(@as(usize, 300 * 1024), a.data.tool_result.output.len);
            try std.testing.expect(b.data.tool_result.output.len < 10 * 1024);
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), seen);
}

test "PZZ Pi shell replay a command before the first prompt survives the deferred file" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fs = try Store.init(.{ .alloc = a, .work = a, .dir = try tmp.dir.openDir(iog.get(), ".", .{}) });
    defer fs.deinit();
    const store = fs.sessionStore();
    try store.append("new", .{ .data = .{ .tool_result = .{
        .id = "",
        .output = "first-output",
        .bash = .{ .command = "first-command", .exit_code = 0 },
    } } });
    try std.testing.expectError(error.FileNotFound, @import("document.zig").load(a, tmp.dir, "new"));
    const before = try store.replay("new");
    defer before.deinit();
    try store.append("new", .{ .data = .{ .prompt = .{ .text = "next" } } });
    try store.append("new", .{ .data = .{ .text = .{ .text = "reply" } } });
    const after = try store.replay("new");
    defer after.deinit();
    for ([_]*session.Reader{ before, after }) |snapshot| {
        const event = (try snapshot.next()).?;
        try std.testing.expect(event.isBashExecution());
        try std.testing.expectEqualStrings("first-command", event.data.tool_result.bash.?.command);
        try std.testing.expectEqualStrings("first-output", event.data.tool_result.output);
    }
    try std.testing.expect(try before.next() == null);
    try std.testing.expectEqualStrings("next", (try after.next()).?.data.prompt.text);
    try std.testing.expectEqualStrings("reply", (try after.next()).?.data.text.text);
    try std.testing.expect(try after.next() == null);
}
