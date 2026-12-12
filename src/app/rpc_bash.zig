//! Pi's user shell is separate from an assistant tool call. The worker
//! owns the subprocess and streams only sanitized output. Session mutation
//! and the final RPC reply belong to the dispatcher after join.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const core = @import("../core.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");
const pi_shell = @import("../core/pi_shell.zig");
const Responder = @import("../modes/rpc_record.zig").Responder;
const RpcInput = @import("rpc_input.zig").RpcInput;

const Cleaner = struct {
    decoder: pi_exec.Utf8Decoder = .{},
    escape: enum { plain, start, csi, string, string_end } = .plain,
    decoded: std.ArrayList(u8) = .empty,

    fn keep(self: *Cleaner, cp: u21) bool {
        switch (self.escape) {
            .plain => switch (cp) {
                0x1b => self.escape = .start,
                0x9b => self.escape = .csi,
                0x90, 0x98, 0x9d, 0x9e, 0x9f => self.escape = .string,
                '\t', '\n' => return true,
                0xfff9...0xfffb => return false,
                else => return cp >= 0x20 and (cp < 0x7f or cp > 0x9f),
            },
            .start => switch (cp) {
                '[' => self.escape = .csi,
                ']', 'P', 'X', '^', '_' => self.escape = .string,
                0x20...0x2f => {},
                else => self.escape = .plain,
            },
            .csi => {
                if (cp == 0x1b) self.escape = .start else if (cp >= 0x40 and cp <= 0x7e) self.escape = .plain;
            },
            .string, .string_end => {
                if (cp == 7 or cp == 0x9c or (self.escape == .string_end and cp == '\\')) {
                    self.escape = .plain;
                } else self.escape = if (cp == 0x1b) .string_end else .string;
            },
        }
        return false;
    }

    fn feed(self: *Cleaner, a: std.mem.Allocator, bytes: ?[]const u8) ![]const u8 {
        self.decoded.clearRetainingCapacity();
        if (bytes) |data| try self.decoder.feed(a, &self.decoded, data) else try self.decoder.finish(a, &self.decoded);
        // In-place filtering keeps only the current read and a fixed amount of
        // escape state, even for an unterminated OSC string.
        var iter = std.unicode.Utf8View.initUnchecked(self.decoded.items).iterator();
        var len: usize = 0;
        while (iter.nextCodepointSlice()) |part| {
            const cp = try std.unicode.utf8Decode(part);
            if (!self.keep(cp)) continue;
            std.mem.copyForwards(u8, self.decoded.items[len..][0..part.len], part);
            len += part.len;
        }
        return self.decoded.items[0..len];
    }
};

const Output = struct {
    sink: core.tools.Sink = .{ .vt = &core.tools.Sink.Bind(@This(), push).vt },
    reply: Responder,
    id: ?[]const u8,
    clean: Cleaner = .{},
    acc: pi_exec.Accumulator,
    saved: bool = false,

    fn init(reply: Responder, id: ?[]const u8) !Output {
        return .{
            .reply = reply,
            .id = id,
            .acc = .{ .alloc = reply.alloc, .temp_dir = try pi_exec.tempDir(reply.alloc) },
        };
    }

    fn deinit(self: *Output) void {
        self.clean.decoded.deinit(self.reply.alloc);
        // Only an appended entry can give the caller a way to find the
        // log. Discard an unpublished log on worker, wire or save failure.
        const temp_dir = self.acc.temp_dir;
        if (!self.saved) {
            if (self.acc.temp_path) |path| {
                self.acc.closeTemp() catch |err| {
                    std.log.warn("could not flush discarded shell output: {s}", .{@errorName(err)});
                };
                iog.deleteFileAbsolute(path) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => std.log.warn("could not remove discarded shell output: {s}", .{@errorName(err)}),
                };
            }
        }
        self.acc.deinit();
        self.reply.alloc.free(temp_dir);
    }

    fn push(self: *Output, event: core.tools.Event) !void {
        if (event == .output) try self.feed(event.output.chunk);
    }

    fn feed(self: *Output, bytes: ?[]const u8) !void {
        const text = try self.clean.feed(self.reply.alloc, bytes);
        if (text.len == 0) return;
        try self.acc.append(text);
        try self.reply.bashUpdate(self.id, text);
    }

    fn finish(self: *Output) !pi_exec.Accumulator.Snapshot {
        try self.feed(null);
        try self.acc.finish();
        const snap = try self.acc.shellSnapshot();
        try self.acc.closeTemp();
        return snap;
    }
};

pub const Task = struct {
    input: *RpcInput,
    output: Output,
    command: []const u8,
    excluded: bool,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    cancel_src: core.tools.CancelSrc = .{ .vt = &core.tools.CancelSrc.Bind(@This(), canceled).vt },
    parent: ?*core.loop.CancelSrc,
    failure: ?anyerror = null,
    result: Result = undefined,

    pub const Result = struct {
        output: []const u8,
        exitCode: ?i64,
        cancelled: bool,
        truncated: bool,
        fullOutputPath: ?[]const u8,
    };

    pub fn start(input: *RpcInput, reply: Responder, request_id: ?[]const u8, command: []const u8, excluded: bool, parent: ?*core.loop.CancelSrc) !*Task {
        const a = reply.alloc;
        const task = try a.create(Task);
        errdefer a.destroy(task);
        const owned_id = if (request_id) |s| try a.dupe(u8, s) else null;
        errdefer if (owned_id) |s| a.free(s);
        const text = try a.dupe(u8, command);
        errdefer a.free(text);
        task.* = .{
            .input = input,
            .output = try Output.init(reply, owned_id),
            .command = text,
            .excluded = excluded,
            .parent = parent,
        };
        errdefer task.output.deinit();
        task.thread = try input.spawnShell(work, .{task});
        return task;
    }

    pub fn id(self: *const Task) ?[]const u8 {
        return self.output.id;
    }

    pub fn requestStop(self: *Task) void {
        self.stopped.store(true, .release);
    }

    fn canceled(self: *Task) bool {
        if (self.stopped.load(.acquire)) return true;
        return if (self.parent) |parent| parent.isCanceled() else false;
    }

    fn work(self: *Task) void {
        defer self.input.finishTurn(&self.done);
        self.result = self.execute() catch |err| {
            self.failure = err;
            return;
        };
    }

    fn execute(self: *Task) !Result {
        const final = try core.tools.bash.runUserBash(self.output.reply.alloc, self.command, &self.cancel_src, &self.output.sink);
        const snap = try self.output.finish();
        const outcome = pi_shell.outcomeOf(final, false);
        return .{
            .output = snap.content,
            .exitCode = switch (outcome) {
                .exited => |code| if (builtin.os.tag == .windows) @as(u32, @bitCast(code)) else code,
                else => null,
            },
            .cancelled = outcome == .aborted,
            .truncated = snap.truncation.truncated,
            .fullOutputPath = snap.full_output_path,
        };
    }

    pub fn join(self: *Task) !Result {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        if (self.failure) |err| return err;
        return self.result;
    }

    pub fn event(self: *const Task, publish_existing: bool) core.session.Event {
        std.debug.assert(self.thread == null and self.failure == null);
        return .{
            .at_ms = iog.unixMilli(),
            .publish_existing = publish_existing,
            .data = .{ .tool_result = .{
                .id = "",
                .output = self.result.output,
                .is_err = self.result.cancelled or (self.result.exitCode orelse 0) != 0,
                .bash = .{
                    .command = self.command,
                    .exit_code = self.result.exitCode,
                    .cancelled = self.result.cancelled,
                    .truncated = self.result.truncated,
                    .full_output_path = self.result.fullOutputPath,
                    .exclude_from_context = self.excluded,
                },
            } },
        };
    }

    pub fn deinit(self: *Task) void {
        if (self.thread) |thread| {
            self.requestStop();
            thread.join();
        }
        const a = self.output.reply.alloc;
        a.free(self.command);
        if (self.output.id) |s| a.free(s);
        self.output.deinit();
        a.destroy(self);
    }
};

test "PZZ RPC shell cleans ANSI and Unicode across every split and flushes partial UTF-8" {
    const a = std.testing.allocator;
    const raw = "\x1b[31mred\x1b[0m\x00\r\n\x1b]0;title\x07snow \xe2\x98\x83\x1b]8;;link\x1b\\\t\xef\xbf\xb9end\xe2\x98";
    const want = "red\nsnow \xe2\x98\x83\tend\xef\xbf\xbd";
    for (0..raw.len + 1) |split| {
        var clean: Cleaner = .{};
        defer clean.decoded.deinit(a);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        try text.appendSlice(a, try clean.feed(a, raw[0..split]));
        try text.appendSlice(a, try clean.feed(a, raw[split..]));
        try text.appendSlice(a, try clean.feed(a, null));
        try std.testing.expectEqualStrings(want, text.items);
    }
}

test "PZZ RPC shell sends only complete visible characters and omits a missing id" {
    const a = std.testing.allocator;
    var wire: std.Io.Writer.Allocating = .init(a);
    defer wire.deinit();
    var output = try Output.init(.{ .alloc = a, .pi = true, .out = &wire.writer }, null);
    defer output.deinit();
    try output.feed("\x1b[1");
    try output.feed("m\xe2");
    try output.feed("\x98");
    try std.testing.expectEqual(@as(usize, 0), wire.written().len);
    try output.feed("\x83\x1b[0m\r\n");
    const snap = try output.finish();
    try std.testing.expectEqualStrings("\xe2\x98\x83\n", snap.content);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, wire.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("id") == null);
    try std.testing.expectEqualStrings("bash_execution_update", obj.get("type").?.string);
    try std.testing.expectEqualStrings(snap.content, obj.get("delta").?.string);
}

test "PZZ RPC shell keeps the final line after rolling midline" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "\n", "\nOK\n", "\nOK\n\n", "" }, [_][]const u8{ "xxxxxxxx", "OK", "OK\n", "xxxxxxxx" }) |suffix, expected| {
        var wire: std.Io.Writer.Allocating = .init(a);
        defer wire.deinit();
        var output: Output = .{
            .reply = .{ .alloc = a, .pi = true, .out = &wire.writer },
            .id = null,
            .acc = .{ .alloc = a, .max_bytes = 8, .temp_dir = try iog.realpathAlloc(a, tmp.dir, ".") },
        };
        defer output.deinit();
        try output.feed(&@as([51]u8, @splat('x')));
        try output.feed(suffix);
        const snap = try output.finish();
        try std.testing.expect(snap.truncation.truncated);
        try std.testing.expectEqualStrings(expected, snap.content);
        try std.testing.expectEqual(expected.len, snap.truncation.output_bytes);
        try std.testing.expectEqual(51 + suffix.len, snap.truncation.total_bytes);
    }
}

test "PZZ RPC shell discards only unpublished output files on shutdown or save failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..3) |mode| {
        var wire: std.Io.Writer.Allocating = .init(a);
        defer wire.deinit();
        const path = blk: {
            var output: Output = .{
                .reply = .{ .alloc = a, .pi = true, .out = &wire.writer },
                .id = null,
                .acc = .{ .alloc = a, .max_bytes = 8, .temp_dir = try iog.realpathAlloc(a, tmp.dir, ".") },
            };
            defer output.deinit();
            try output.feed("before\nafter\n");
            if (mode != 0) _ = try output.finish();
            output.saved = mode == 2;
            try iog.accessAbsolute(output.acc.temp_path.?, .{});
            break :blk try a.dupe(u8, output.acc.temp_path.?);
        };
        defer a.free(path);
        if (mode == 2) {
            try iog.accessAbsolute(path, .{});
        } else {
            try std.testing.expectError(error.FileNotFound, iog.accessAbsolute(path, .{}));
        }
    }
}

test "PZZ RPC shell refuses protected and malformed commands without starting a process" {
    const a = std.testing.allocator;
    const Guard = struct {
        cancel_src: core.tools.CancelSrc = .{ .vt = &core.tools.CancelSrc.Bind(@This(), canceled).vt },
        fn canceled(_: *@This()) bool {
            return false;
        }
    };
    var guard: Guard = .{};
    var wire: std.Io.Writer.Allocating = .init(a);
    defer wire.deinit();
    var output = try Output.init(.{ .alloc = a, .pi = true, .out = &wire.writer }, "refused");
    defer output.deinit();
    try std.testing.expectError(error.Denied, core.tools.bash.runUserBash(a, "cat ~/.pz/settings.json", &guard.cancel_src, &output.sink));
    try std.testing.expectError(error.InvalidArgs, core.tools.bash.runUserBash(a, "bad\x00input", &guard.cancel_src, &output.sink));
    try std.testing.expectEqual(@as(usize, 0), wire.written().len);
}
