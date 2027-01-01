//! One reader owns stdin. The RPC loop consumes its lines in order, either
//! waiting for an idle command or servicing commands during a provider turn.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const watchdog_messages = @import("watchdog_delivery.zig");

pub const RpcInput = struct {
    alloc: std.mem.Allocator,
    in: *std.Io.Reader,
    pi: bool = false,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    queue: std.ArrayListUnmanaged(Line) = .empty,
    head: usize = 0,
    /// Idle demand is for exactly one line, including a read already in progress.
    want: bool = false,
    notified: bool = false,
    looking: bool = false,
    // Only a model turn treats a concurrent prompt as steering input.
    shell: bool = false,
    shell_remaining: usize = 0,
    turn: u64 = 0,
    first_byte_turn: u64 = 0,
    closed: bool = false,
    /// Stdin is closed and the turn's loop has taken its last line: nothing
    /// that turn still asks can be answered.
    ended: std.atomic.Value(bool) = .init(false),
    /// The turn's loop gets the end of stdin as a line without text, once, as an idle loop
    /// does. A client whose end stops its turn (ACP) needs it there.
    report_end: bool = false,
    err: ?anyerror = null,
    reading: bool = false,
    thr: ?std.Io.Future(void) = null,
    test_turn_wait: if (builtin.is_test) std.Io.Event else void = if (builtin.is_test) .unset else {},

    pub const Line = struct {
        /// The caller owns the complete line, including its newline when present.
        text: ?[]u8,
        while_running: bool,
        notified: bool = false,
        oversized: bool = false,
    };

    pub fn watchdogNotifier(self: *RpcInput) watchdog_messages.Bridge.Notifier {
        return .{ .context = self, .notify_fn = notifyWatchdog };
    }

    fn notifyWatchdog(ctx: ?*anyopaque) void {
        const self: *RpcInput = @ptrCast(@alignCast(ctx.?));
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.notified = true;
        self.cv.broadcast(io);
    }

    pub fn start(self: *RpcInput) !void {
        self.thr = try std.Io.concurrent(iog.get(), readerLoop, .{self});
    }

    pub fn deinit(self: *RpcInput) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        self.closed = true;
        self.want = false;
        self.looking = false;
        self.cv.broadcast(io);
        self.mu.unlock(io);

        // cancel also joins. The input, its buffer and the queue all have to
        // outlive a read blocked on a pipe whose writer is still open.
        if (self.thr) |*task| task.cancel(io);
        for (self.queue.items[self.head..]) |line| {
            if (line.text) |text| self.alloc.free(text);
        }
        self.queue.deinit(self.alloc);
        self.* = undefined;
    }

    fn pop(self: *RpcInput) ?Line {
        if (self.head == self.queue.items.len) return null;
        const line = self.queue.items[self.head];
        self.head += 1;
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
        }
        return line;
    }

    /// Return a line, an idle delivery notification or EOF, in that order.
    pub fn next(self: *RpcInput) !Line {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (true) {
            if (self.pop()) |line| return line;
            if (self.notified) {
                self.notified = false;
                return .{ .text = null, .while_running = false, .notified = true };
            }
            if (self.err) |err| return err;
            if (self.closed) return .{ .text = null, .while_running = false };
            if (!self.reading and !self.want) {
                self.want = true;
                self.cv.broadcast(io);
            }
            try self.cv.wait(io, &self.mu);
        }
    }

    /// beginLookAhead starts the reader. EOF still leaves a running worker.
    /// Leave watchdog delivery and any lines remaining at completion to next.
    pub fn nextDuringTurn(self: *RpcInput, done: *const std.atomic.Value(bool)) !?Line {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        // A settled worker may still be flushing output. Leave lines for
        // idle dispatch once the caller has joined that worker.
        while (self.looking and !done.load(.acquire)) {
            if (self.pop()) |line| return line;
            if (self.err) |err| return err;
            if (self.closed and !self.ended.swap(true, .acq_rel) and self.report_end) {
                return .{ .text = null, .while_running = true };
            }
            if (builtin.is_test) self.test_turn_wait.set(io);
            try self.cv.wait(io, &self.mu);
        }
        // A blocked writer can leave complete commands in the queue when
        // the shell exits. Dispatch those with the shell still selected,
        // before joining it and starting a held prompt. Later lines stay idle.
        if (self.shell_remaining != 0) {
            self.shell_remaining -= 1;
            return self.pop().?;
        }
        return null;
    }

    pub fn hasLine(self: *RpcInput) bool {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        return self.head < self.queue.items.len;
    }

    // A failed spawn must leave lookahead unchanged. Hold the input lock
    // through publication so even a fast finishTurn cannot overtake it.
    pub fn spawnTurn(self: *RpcInput, comptime spawn: anytype, comptime entry: anytype, args: anytype) !std.Thread {
        return self.spawnWorker(false, spawn, entry, args);
    }

    pub fn spawnShell(self: *RpcInput, comptime entry: anytype, args: anytype) !std.Thread {
        return self.spawnWorker(true, std.Thread.spawn, entry, args);
    }

    fn spawnWorker(self: *RpcInput, shell: bool, comptime spawn: anytype, comptime entry: anytype, args: anytype) !std.Thread {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const thread = try spawn(.{}, entry, args);
        self.beginLocked(io);
        self.shell = shell;
        return thread;
    }

    pub fn beginLookAhead(self: *RpcInput) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.beginLocked(io);
    }

    fn beginLocked(self: *RpcInput, io: std.Io) void {
        self.turn +%= 1;
        self.shell = false;
        self.looking = true;
        self.cv.broadcast(io);
    }

    pub fn endLookAhead(self: *RpcInput) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.looking = false;
        self.cv.broadcast(io);
    }

    pub fn finishTurn(self: *RpcInput, done: *std.atomic.Value(bool)) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.shell) self.shell_remaining = self.queue.items.len - self.head;
        self.looking = false;
        done.store(true, .release);
        self.cv.broadcast(io);
    }

    fn readLineAlloc(self: *RpcInput) !?[]u8 {
        if (self.in.buffer.len != 0) return self.readBufferedLine(self.in);
        // peekGreedy needs one byte of storage. A temporary buffer any larger
        // could retain part of the next command when this call returns.
        var byte: [1]u8 = undefined;
        var buffered = self.in.limited(.unlimited, &byte);
        return self.readBufferedLine(&buffered.interface);
    }

    const pi_line_limit = 8 * 1024 * 1024;

    /// Include LF or CRLF in the budget. Pi transports image data inline.
    /// A non-empty final line at EOF is delivered once without adding a newline.
    fn readBufferedLine(self: *RpcInput, reader: *std.Io.Reader) !?[]u8 {
        const alloc = self.alloc;
        const limit: usize = if (self.pi) pi_line_limit else 128 * 1024;
        var line: std.ArrayListUnmanaged(u8) = .empty;
        errdefer line.deinit(alloc);
        while (true) {
            const chunk = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            // A blocked read can span a whole turn without receiving a byte.
            // Only a line already in progress belongs to the earlier turn.
            if (line.items.len == 0) {
                const io = iog.get();
                self.mu.lockUncancelable(io);
                self.first_byte_turn = self.turn;
                self.mu.unlock(io);
            }
            const room = limit - line.items.len;
            const window = chunk[0..@min(room + 1, chunk.len)];
            const lf = std.mem.findScalar(u8, window, '\n');
            const n = if (lf) |index| index + 1 else window.len;
            if (n > room) {
                if (!self.pi) return error.StreamTooLong;
                _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
                    error.EndOfStream => return error.PiLineTooLong,
                    else => return err,
                };
                return error.PiLineTooLong;
            }

            // Allocate a single complete command exactly once. Grow partial
            // lines geometrically, without reserving past the protocol limit.
            const needed = line.items.len + n;
            if (needed > line.capacity) {
                const capacity = if (lf != null) needed else @max(needed, @min(limit, 2 * line.capacity));
                try line.ensureTotalCapacityPrecise(alloc, capacity);
            }
            line.appendSliceAssumeCapacity(window[0..n]);
            reader.toss(n);
            if (lf != null) break;
        }
        if (line.items.len == 0) return null;
        if (line.items.len == line.capacity) return line.toOwnedSliceAssert();
        return try line.toOwnedSlice(alloc);
    }

    fn readerLoop(self: *RpcInput) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (!self.closed) {
            if (!self.want and !self.looking) {
                // deinit publishes closed and wakes us before canceling the task.
                self.cv.waitUncancelable(io, &self.mu);
                continue;
            }

            self.want = false;
            self.reading = true;
            self.mu.unlock(io);
            const result = self.readLineAlloc();
            self.mu.lockUncancelable(io);
            self.reading = false;
            defer self.cv.broadcast(io);

            const text = (result catch |err| {
                if (err == error.PiLineTooLong and !self.closed) {
                    self.queue.append(self.alloc, .{ .text = null, .while_running = false, .oversized = true }) catch |failure| {
                        self.err = failure;
                        self.closed = true;
                        return;
                    };
                    continue;
                }
                self.err = err;
                self.closed = true;
                return;
            }) orelse {
                self.closed = true;
                return;
            };
            if (self.closed) {
                self.alloc.free(text);
                return;
            }
            // A partial line can outlive a turn and finish during a later one.
            // Only a read wholly inside the same turn needs streamingBehavior.
            const while_running = self.looking and !self.shell and self.first_byte_turn == self.turn;
            self.queue.append(self.alloc, .{ .text = text, .while_running = while_running }) catch |err| {
                self.alloc.free(text);
                self.err = err;
                self.closed = true;
                return;
            };
        }
    }
};

const test_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

fn waitForEvent(event: *std.Io.Event) !void {
    const io = iog.get();
    const deadline = test_timeout.toDeadline(io);
    while (!event.isSet()) event.waitTimeout(io, deadline) catch |err| {
        if (err == error.Timeout and std.Io.Clock.now(.awake, io).nanoseconds < deadline.deadline.raw.nanoseconds) continue;
        return err;
    };
}

fn waitForInputEnd(input: *RpcInput) !void {
    const io = iog.get();
    const deadline = test_timeout.toDeadline(io);
    input.mu.lockUncancelable(io);
    defer input.mu.unlock(io);
    while (!input.closed) try input.cv.waitTimeout(io, &input.mu, deadline);
}

const TestPipe = struct {
    const win = std.os.windows;
    extern "kernel32" fn CreatePipe(read: *win.HANDLE, write: *win.HANDLE, attrs: ?*anyopaque, size: win.DWORD) callconv(.winapi) win.BOOL;

    reader: std.Io.File,
    writer: std.Io.File,

    fn open() !TestPipe {
        var handles: [2]std.Io.File.Handle = undefined;
        switch (builtin.os.tag) {
            .linux => {
                if (std.os.linux.errno(std.os.linux.pipe2(&handles, .{ .CLOEXEC = true })) != .SUCCESS) return error.TestPipeFailed;
            },
            .windows => {
                if (!CreatePipe(&handles[0], &handles[1], null, 0).toBool()) return error.TestPipeFailed;
            },
            else => return error.SkipZigTest,
        }
        return .{
            .reader = .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
            .writer = .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
        };
    }

    // Report entry into the real pipe read. The test supplies just the missing
    // newline on the first read, then leaves the writer open for the second.
    const Probe = struct {
        reader: std.Io.Reader,
        file: std.Io.File,
        first: std.Io.Event = .unset,
        second: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("reader", r));
            const io = iog.get();
            const dest = limit.slice(try w.writableSliceGreedy(1));
            if (self.first.isSet()) self.second.set(io) else self.first.set(io);
            const n = self.file.readStreaming(io, &.{dest}) catch |err| {
                self.failure = err;
                if (err == error.EndOfStream) return error.EndOfStream;
                return error.ReadFailed;
            };
            w.advance(n);
            return n;
        }
    };

    fn stop(input: *RpcInput, joined: *std.Io.Event) void {
        input.deinit();
        joined.set(iog.get());
    }
};

test "PZZ RPC reader keeps a partial line across turns and joins a blocked read with the pipe open" {
    try expectCrossTurnRead("part", false);
}

test "PZZ RPC reader assigns a fresh line to the active turn after an earlier empty read blocked" {
    try expectCrossTurnRead("", true);
}

fn expectCrossTurnRead(prefix: []const u8, while_running: bool) !void {
    const io = iog.get();
    const pipe = try TestPipe.open();
    defer pipe.reader.close(io);
    var buf: [32]u8 = undefined;
    @memcpy(buf[0..prefix.len], prefix);
    var probe: TestPipe.Probe = .{
        .reader = .{ .vtable = &.{ .stream = TestPipe.Probe.stream }, .buffer = &buf, .seek = 0, .end = prefix.len },
        .file = pipe.reader,
    };
    const alloc = std.testing.allocator;
    var input: RpcInput = .{ .alloc = alloc, .in = &probe.reader };
    var joined: std.Io.Event = .unset;
    const stopping = start: {
        errdefer {
            pipe.writer.close(io);
            input.deinit();
        }
        try input.start();
        var done = std.atomic.Value(bool).init(false);
        input.beginLookAhead();
        try waitForEvent(&probe.first);
        input.finishTurn(&done);
        done.store(false, .release);
        input.beginLookAhead();
        try pipe.writer.writeStreamingAll(io, if (prefix.len == 0) "part\n" else "\n");
        try waitForEvent(&probe.second);
        try std.testing.expect(input.hasLine());
        const line = try input.nextDuringTurn(&done) orelse return error.MissingLine;
        defer alloc.free(line.text.?);
        try std.testing.expectEqualStrings("part\n", line.text.?);
        try std.testing.expectEqual(while_running, line.while_running);
        input.finishTurn(&done);
        break :start try std.Thread.spawn(.{}, TestPipe.stop, .{ &input, &joined });
    };
    // Closing the writer only after the wait also rescues a failed cancel on timeout.
    defer {
        pipe.writer.close(io);
        stopping.join();
    }
    try waitForEvent(&joined);
    try std.testing.expectEqual(error.Canceled, probe.failure orelse return error.ReaderDidNotExit);
}

test "PZZ RPC reader keeps a prompt during a shell separate from model steering" {
    const alloc = std.testing.allocator;
    var reader = std.Io.Reader.fixed("next\n");
    var input: RpcInput = .{ .alloc = alloc, .in = &reader };
    defer input.deinit();
    var done = std.atomic.Value(bool).init(false);
    var release: std.Io.Event = .unset;
    const Worker = struct {
        fn run(in: *RpcInput, signal: *std.Io.Event, finished: *std.atomic.Value(bool)) void {
            signal.waitUncancelable(iog.get());
            in.finishTurn(finished);
        }
    };
    const thread = try input.spawnShell(Worker.run, .{ &input, &release, &done });
    defer {
        release.set(iog.get());
        thread.join();
    }
    try input.start();
    try waitForInputEnd(&input);
    const line = (try input.nextDuringTurn(&done)).?;
    defer alloc.free(line.text.?);
    try std.testing.expect(!line.while_running);
    try std.testing.expectEqualStrings("next\n", line.text.?);
}

test "PZZ RPC reader drains shell requests and controls before a held prompt can start" {
    const a = std.testing.allocator;
    var reader = std.Io.Reader.fixed("prompt\nbash\nabort\n");
    var input: RpcInput = .{ .alloc = a, .in = &reader };
    defer input.deinit();
    var done = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run() void {}
    };
    // Let the reader finish while the dispatcher is still delivering a
    // response. Signal completion before it comes back to poll the queue.
    const thread = try input.spawnShell(Worker.run, .{});
    thread.join();
    try input.start();
    const first = (try input.nextDuringTurn(&done)).?;
    defer a.free(first.text.?);
    try std.testing.expectEqualStrings("prompt\n", first.text.?);
    try waitForInputEnd(&input);
    input.finishTurn(&done);
    try input.queue.ensureUnusedCapacity(a, 1);
    input.queue.appendAssumeCapacity(.{ .text = try a.dupe(u8, "later\n"), .while_running = false });
    for ([_][]const u8{ "bash\n", "abort\n" }) |expected| {
        const line = (try input.nextDuringTurn(&done)) orelse return error.PrematureShellJoin;
        defer a.free(line.text.?);
        try std.testing.expectEqualStrings(expected, line.text.?);
        try std.testing.expect(!line.while_running);
    }
    try std.testing.expect(try input.nextDuringTurn(&done) == null);
    const idle = try input.next();
    defer a.free(idle.text.?);
    try std.testing.expectEqualStrings("later\n", idle.text.?);
}

test "PZZ RPC reader reserves a prompt after agent_end for dispatch after join" {
    const alloc = std.testing.allocator;
    var reader = std.Io.Reader.fixed("");
    var input: RpcInput = .{ .alloc = alloc, .in = &reader };
    defer input.deinit();
    var done = std.atomic.Value(bool).init(false);
    input.beginLookAhead();
    input.endLookAhead();
    try input.queue.ensureUnusedCapacity(alloc, 1);
    input.queue.appendAssumeCapacity(.{ .text = try alloc.dupe(u8, "next\n"), .while_running = false });
    try std.testing.expect(try input.nextDuringTurn(&done) == null);
    try std.testing.expect(!done.load(.acquire) and input.hasLine());
    input.finishTurn(&done);
    const fresh = try input.next();
    defer alloc.free(fresh.text.?);
    try std.testing.expect(!fresh.while_running);
    try std.testing.expectEqualStrings("next\n", fresh.text.?);
}

test "PZZ RPC reader completion leaves queued lines for idle input and frees only unread lines" {
    const alloc = std.testing.allocator;
    var reader = std.Io.Reader.fixed("one\ntwo\nthree\n");
    var input: RpcInput = .{ .alloc = alloc, .in = &reader };
    try input.start();
    defer input.deinit();
    var done = std.atomic.Value(bool).init(false);
    input.beginLookAhead();
    try waitForInputEnd(&input);
    try std.testing.expect(input.hasLine());
    const first = try input.nextDuringTurn(&done) orelse return error.MissingLine;
    defer alloc.free(first.text.?);
    try std.testing.expect(first.while_running);
    try std.testing.expectEqualStrings("one\n", first.text.?);
    input.finishTurn(&done);
    try std.testing.expect(try input.nextDuringTurn(&done) == null);
    const second = try input.next();
    defer alloc.free(second.text.?);
    try std.testing.expectEqualStrings("two\n", second.text.?);
    try std.testing.expect(input.hasLine());
}

test "PZZ RPC reader waits through EOF without consuming the idle watchdog wake" {
    const io = iog.get();
    var reader = std.Io.Reader.fixed("");
    var input: RpcInput = .{ .alloc = std.testing.allocator, .in = &reader, .closed = true };
    defer input.deinit();
    var done = std.atomic.Value(bool).init(false);
    input.beginLookAhead();
    const notifier = input.watchdogNotifier();
    notifier.notify_fn(notifier.context);
    var waiting = try std.Io.concurrent(io, RpcInput.nextDuringTurn, .{ &input, &done });
    try std.testing.expectError(error.Canceled, waiting.cancel(io));
    input.finishTurn(&done);
    try std.testing.expect((try input.next()).notified);
    try std.testing.expect((try input.next()).text == null);
}

test "PZZ RPC reader finishTurn wakes a blocked waiter at EOF before idle watchdog delivery" {
    const io = iog.get();
    var reader = std.Io.Reader.fixed("");
    var input: RpcInput = .{ .alloc = std.testing.allocator, .in = &reader };
    try input.start();
    defer input.deinit();
    var done = std.atomic.Value(bool).init(false);
    input.beginLookAhead();
    try waitForInputEnd(&input);
    const notifier = input.watchdogNotifier();
    notifier.notify_fn(notifier.context);

    const Waiter = struct {
        returned: std.Io.Event = .unset,
        result: anyerror!?RpcInput.Line = undefined,

        fn run(self: *@This(), source: *RpcInput, finished: *const std.atomic.Value(bool)) void {
            self.result = source.nextDuringTurn(finished);
            self.returned.set(iog.get());
        }
    };
    var waiter: Waiter = .{};
    {
        var task = try std.Io.concurrent(io, Waiter.run, .{ &waiter, &input, &done });
        errdefer task.cancel(io);
        // The waiter holds mu when it sets test_turn_wait. finishTurn cannot
        // acquire mu until cv.wait has registered the waiter and released mu.
        try waitForEvent(&input.test_turn_wait);
        try std.testing.expect(!waiter.returned.isSet());
        input.finishTurn(&done);
        try waitForEvent(&waiter.returned);
        task.await(io);
    }
    try std.testing.expect(try waiter.result == null);
    try std.testing.expect((try input.next()).notified);
    const eof = try input.next();
    try std.testing.expect(!eof.notified and eof.text == null);
}

test "PZZ RPC reader propagates an input failure during a turn" {
    var reader = std.Io.Reader.failing;
    var input: RpcInput = .{ .alloc = std.testing.allocator, .in = &reader };
    try input.start();
    defer input.deinit();
    const done = std.atomic.Value(bool).init(false);
    input.beginLookAhead();
    try waitForInputEnd(&input);
    try std.testing.expect(input.err != null);
    try std.testing.expectError(error.ReadFailed, input.nextDuringTurn(&done));
}

fn expectRpcLine(input: *RpcInput, expected: []const u8) !void {
    const line = try input.readLineAlloc() orelse return error.MissingLine;
    defer input.alloc.free(line);
    try std.testing.expectEqualStrings(expected, line);
}

test "PZZ RPC line spans short reads and leaves the following commands in order" {
    const first = "{\"cmd\":\"prompt\",\"text\":\"a long prompt\"}\r\n";
    const last = "{\"cmd\":\"quit\"}\n";
    var source = std.Io.Reader.fixed(first ++ "\n" ++ last);
    var buf: [7]u8 = undefined;
    var limited = source.limited(.unlimited, &buf);
    var input: RpcInput = .{ .alloc = std.testing.allocator, .in = &limited.interface };
    try expectRpcLine(&input, first);
    try expectRpcLine(&input, "\n");
    try expectRpcLine(&input, last);
    try std.testing.expect(try input.readLineAlloc() == null);
}

test "PZZ RPC line delivers the final unterminated JSON command exactly once" {
    const last = "{\"cmd\":\"quit\"}";
    var reader = std.Io.Reader.fixed("{}\n" ++ last);
    var input: RpcInput = .{ .alloc = std.testing.allocator, .in = &reader };
    try expectRpcLine(&input, "{}\n");
    try expectRpcLine(&input, last);
    try std.testing.expect(try input.readLineAlloc() == null);
}

test "PZZ RPC line drops one oversized Pi request and recovers the next boundary" {
    const a = std.testing.allocator;
    const n = RpcInput.pi_line_limit;
    const tail = "next\n";
    const payload = try a.alloc(u8, n + 1 + tail.len);
    defer a.free(payload);
    @memset(payload, 'x');
    payload[n] = '\n';
    @memcpy(payload[n + 1 ..], tail);
    var source = std.Io.Reader.fixed(payload);
    var buf: [4096]u8 = undefined;
    var limited = source.limited(.unlimited, &buf);
    var input: RpcInput = .{ .alloc = a, .in = &limited.interface, .pi = true };
    defer input.deinit();
    try input.start();
    try std.testing.expect((try input.next()).oversized);
    const next = try input.next();
    defer a.free(next.text.?);
    try std.testing.expectEqualStrings(tail, next.text.?);
    try std.testing.expect((try input.next()).text == null);
}

test "PZZ RPC line accepts exactly 128 KiB across 4096 byte reads with or without LF" {
    const alloc = std.testing.allocator;
    const bytes = try alloc.alloc(u8, 128 * 1024);
    defer alloc.free(bytes);
    @memset(bytes, 'x');
    for ([_]u8{ '\n', 'x' }) |last| {
        bytes[bytes.len - 1] = last;
        var source = std.Io.Reader.fixed(bytes);
        var buf: [4096]u8 = undefined;
        var limited = source.limited(.unlimited, &buf);
        var input: RpcInput = .{ .alloc = alloc, .in = &limited.interface };
        try expectRpcLine(&input, bytes);
        try std.testing.expect(try input.readLineAlloc() == null);
    }
}

test "PZZ RPC line rejects 128 KiB plus one byte including a trailing LF" {
    const alloc = std.testing.allocator;
    const bytes = try alloc.alloc(u8, 128 * 1024 + 1);
    defer alloc.free(bytes);
    @memset(bytes, 'x');
    for ([_]u8{ '\n', 'x' }) |last| {
        bytes[bytes.len - 1] = last;
        var reader = std.Io.Reader.fixed(bytes);
        var input: RpcInput = .{ .alloc = alloc, .in = &reader };
        try std.testing.expectError(error.StreamTooLong, input.readLineAlloc());
    }
}

test "PZZ RPC line propagates allocation failure while assembling a split command" {
    var source = std.Io.Reader.fixed("{\"cmd\":\"prompt\"}\n{\"cmd\":\"quit\"}\n");
    var buf: [4]u8 = undefined;
    var limited = source.limited(.unlimited, &buf);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var input: RpcInput = .{ .alloc = failing.allocator(), .in = &limited.interface };
    try std.testing.expectError(error.OutOfMemory, input.readLineAlloc());
}
