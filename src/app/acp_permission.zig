//! What an ACP session asks its client before a call runs (`docs/acp-mode.md`, Permissions).
//!
//! `Asker` stands where the terminal has its dialogs: it is the approver of the loop, the gate of
//! the MCP manager and the confirmation of plugin tools. Each question is one
//! `session/request_permission` with an id of its own, so the calls of a batch wait side by side.
//! The question is on the list before it is written, and only an answer with its id ends it. An
//! answer for which nothing waits changes nothing.
//!
//! "For the session" is narrow. What was allowed is kept as the text of `grantAlloc`: the same
//! command of the same tool, the same file, or the same tool with the same arguments.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const wire = @import("../modes/acp_event.zig");

const Value = std.json.Value;
const Approver = core.loop.Approver;
const Confirm = core.tools.plugin.Confirm;
const Gate = core.mcp.manager.Gate;

/// How often a waiting question looks at the turn.
const poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

/// Stands between the session and the number in the id of a question. `acp.zig` finds the session
/// of an answer by what is before the last one.
pub const id_mark = '#';

const Picked = enum { once, session, reject, unusable };

/// A question on its way. It lives in the asker's frame.
const Wait = struct {
    id: []const u8,
    picked: ?Picked = null,
    next: ?*Wait = null,
};

/// What ends a wait besides its answer.
const Stop = union(enum) {
    none,
    turn: *core.loop.CancelSrc,
    call: *core.tools.CancelSrc,

    fn requested(self: Stop) bool {
        return switch (self) {
            .none => false,
            inline else => |source| source.isCanceled(),
        };
    }
};

/// What came of an answer of the client.
pub const Outcome = enum {
    taken,
    /// Nothing waits for it: it is late, a second one, or for a question pz never asked.
    unknown,
    /// The client says that the turn was cancelled.
    cancelled,
};

pub const Asker = struct {
    approver: Approver = .{ .vt = &.{ .check = check, .ask = ask, .asks_all = true } },
    gate: Gate = .{ .vt = &Gate.Bind(Asker, decide).vt },
    confirm: Confirm = .{ .vt = &Confirm.Bind(Asker, askConfirm).vt },
    /// Tools ask from threads of their own.
    alloc: std.mem.Allocator,
    events: *wire.Writer,
    /// Ends the turn that asks.
    turn: *core.loop.CancelSrc,
    /// 0 waits without a limit.
    timeout_ms: u32,

    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    waiting: ?*Wait = null,
    count: u64 = 0,
    granted: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Asker) void {
        std.debug.assert(self.waiting == null);
        var keys = self.granted.keyIterator();
        while (keys.next()) |key| self.alloc.free(key.*);
        self.granted.deinit(self.alloc);
    }

    // ---- the client's answers ----------------------------------------------

    /// `id` and `result` are those of the client's answer. `result` is null when it is an error:
    /// the client could not ask.
    pub fn answer(self: *Asker, id: ?Value, result: ?Value) Outcome {
        const name = id orelse return .unknown;
        if (name != .string) return .unknown;
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var at = self.waiting;
        const wait = while (at) |wait| : (at = wait.next) {
            if (wait.picked == null and std.mem.eql(u8, wait.id, name.string)) break wait;
        } else return .unknown;
        const picked = pick(result);
        // The turn ends, and the question with it. Until then nothing may run.
        if (picked == .cancelled) return .cancelled;
        wait.picked = switch (picked) {
            .cancelled => unreachable,
            inline else => |tag| @field(Picked, @tagName(tag)),
        };
        self.cv.broadcast(io);
        return .taken;
    }

    const Pick = enum { once, session, reject, unusable, cancelled };

    fn pick(result: ?Value) Pick {
        const value = result orelse return .unusable;
        if (value != .object) return .unusable;
        const outcome = value.object.get("outcome") orelse return .unusable;
        if (outcome != .object) return .unusable;
        const kind = outcome.object.get("outcome") orelse return .unusable;
        if (kind != .string) return .unusable;
        if (std.mem.eql(u8, kind.string, "cancelled")) return .cancelled;
        if (!std.mem.eql(u8, kind.string, "selected")) return .unusable;
        const option = outcome.object.get("optionId") orelse return .unusable;
        if (option != .string) return .unusable;
        return switch (std.meta.stringToEnum(wire.Option, option.string) orelse return .unusable) {
            .@"allow-once" => .once,
            .@"allow-session" => .session,
            .reject => .reject,
        };
    }

    // ---- who asks ----------------------------------------------------------

    /// `ask` takes its place.
    fn check(_: *Approver, _: core.loop.CmdCache.Key, _: bool) anyerror!void {
        return error.ApprovalRequired;
    }

    fn ask(approver: *Approver, question: Approver.Question) anyerror!void {
        const self: *Asker = @fieldParentPtr("approver", approver);
        const args = question.args orelse return error.ApprovalRequired;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const file = core.permission.editedFile(arena, self.events.cwd, args);
        try self.settle(arena, .{
            .call_id = question.call.id,
            .title = question.summary,
            .text = question.text,
            .name = question.call.name,
            .args = question.call.args,
            .path = switch (args) {
                .edit => |call| if (call.pi) |pi| pi.abs else call.path,
                .write => |call| if (call.pi) |pi| pi.abs else call.path,
                else => null,
            },
            .session_option = switch (args) {
                .bash => "Allow this command for the session",
                .edit, .write => "Allow changes to this file for the session",
                else => "Allow this exact call for the session",
            },
        }, try grantAlloc(arena, question.call, args, file), if (question.cancel) |source| .{ .turn = source } else .none);
    }

    /// An MCP tool nobody has approved. What the client allows is not written to pz's own list
    /// of approved tools, which holds for every later session.
    fn decide(self: *Asker, req: core.mcp.manager.Request) anyerror!core.mcp.manager.Decision {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const args = std.mem.trim(u8, req.args_json, " \t\r\n");
        const grant = try std.fmt.allocPrint(arena, "mcp\x00{s}\x00{s}\x00{s}", .{ req.server, req.tool, args });
        self.settle(arena, .{
            .call_id = req.call_id,
            .title = try std.fmt.allocPrint(arena, "mcp {s} {s}", .{ req.server, req.tool }),
            .text = try std.fmt.allocPrint(arena, "Run the tool {s} of the MCP server {s}? {s} Arguments: {s}", .{
                req.tool,
                req.server,
                if (req.can_remember) "Nobody has approved it yet." else "This project's own files name the server, so pz asks every time.",
                if (args.len == 0) "{}" else args,
            }),
            .session_option = "Allow this exact call for the session",
        }, if (req.can_remember) grant else null, if (req.cancel) |source| .{ .call = source } else .none) catch |err| return switch (err) {
            error.ApprovalDenied, error.ApprovalRequired => .deny,
            else => err,
        };
        return .allow_once;
    }

    /// A plugin tool asks before one effect, every time.
    fn askConfirm(self: *Asker, req: Confirm.Request) anyerror!Confirm.Answer {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        self.settle(arena_state.allocator(), .{
            .call_id = req.call_id,
            .title = req.message,
            .text = try std.fmt.allocPrint(arena_state.allocator(), "{s}\n{s}", .{ req.title, req.message }),
        }, null, if (req.cancel) |source| .{ .call = source } else .none) catch |err| return switch (err) {
            error.ApprovalDenied, error.ApprovalRequired, error.ApprovalUnanswered => .no,
            else => err,
        };
        return .yes;
    }

    // ---- one question ------------------------------------------------------

    /// Returns when the call may run. `grant` names what the session option would allow, and is
    /// null when there is no such option.
    fn settle(self: *Asker, arena: std.mem.Allocator, asked: wire.Question, grant: ?[]const u8, stop: Stop) !void {
        const io = iog.get();
        var question = asked;
        if (grant == null) question.session_option = null;
        var wait: Wait = .{ .id = undefined };
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (grant) |key| if (self.granted.contains(key)) return;
            self.count += 1;
            wait.id = try std.fmt.allocPrint(arena, "{s}{c}{d}", .{ self.events.sid, id_mark, self.count });
            wait.next = self.waiting;
            self.waiting = &wait;
        }
        defer self.forget(&wait);
        question.id = wait.id;
        // A call the client was never told about cannot be asked about.
        if (!try self.events.ask(question)) return error.ApprovalRequired;
        const picked = self.untilAnswered(&wait, stop) catch |err| {
            // The client knows of a cancelled turn. Of anything else it does not, and would keep
            // its question on the screen.
            if (!self.turn.isCanceled()) try self.events.withdraw(wait.id);
            return err;
        };
        switch (picked) {
            .reject => return error.ApprovalDenied,
            .unusable => {
                std.log.warn("acp: the client did not answer a permission request with one of its options", .{});
                return error.ApprovalRequired;
            },
            .session => if (grant) |key| {
                const owned = try self.alloc.dupe(u8, key);
                errdefer self.alloc.free(owned);
                self.mu.lockUncancelable(io);
                defer self.mu.unlock(io);
                const entry = try self.granted.getOrPut(self.alloc, owned);
                if (entry.found_existing) self.alloc.free(owned);
            } else return error.ApprovalRequired, // It was not among the options.
            .once => {},
        }
        try self.events.resumed(question.call_id);
    }

    fn forget(self: *Asker, wait: *Wait) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var link = &self.waiting;
        while (link.*) |item| : (link = &item.next) if (item == wait) {
            link.* = wait.next;
            return;
        };
    }

    fn untilAnswered(self: *Asker, wait: *Wait, stop: Stop) !Picked {
        const io = iog.get();
        const start = std.Io.Clock.now(.awake, io).nanoseconds;
        const limit = @as(i96, self.timeout_ms) * std.time.ns_per_ms;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (true) {
            // The end of the turn comes first: an answer that was on its way starts nothing.
            if (self.turn.isCanceled() or stop.requested()) return error.Canceled;
            if (wait.picked) |picked| return picked;
            if (limit != 0 and std.Io.Clock.now(.awake, io).nanoseconds - start >= limit) return error.ApprovalUnanswered;
            self.cv.waitTimeout(io, &self.mu, poll) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
    }
};

/// What "for the session" covers for this call: the same command of the same tool, the same file
/// by where it really is, or the same tool with the same arguments. Null when that cannot be said.
fn grantAlloc(arena: std.mem.Allocator, call: core.providers.ToolCall, args: core.tools.Call.Args, file: ?[]const u8) !?[]const u8 {
    switch (args) {
        // A time limit makes no other command. Another folder or environment does, and then the
        // arguments count as they are.
        .bash => |bash| if (bash.cwd == null and bash.env.len == 0)
            return try std.fmt.allocPrint(arena, "command\x00{s}\x00{s}", .{ call.name, bash.cmd }),
        .edit, .write => return try std.fmt.allocPrint(arena, "file\x00{s}", .{file orelse return null}),
        else => {},
    }
    return try std.fmt.allocPrint(arena, "call\x00{s}\x00{s}", .{ call.name, std.mem.trim(u8, call.args, " \t\r\n") });
}

// ---------------------------------------------------------------------------
// tests (over real pipes: `test/acp_permission_run.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;
const schema = @import("../test/acp_schema.zig");

const Flag = struct {
    cancel_src: core.loop.CancelSrc = .{ .vt = &core.loop.CancelSrc.Bind(@This(), canceled).vt },
    set: std.atomic.Value(bool) = .init(false),

    fn canceled(self: *@This()) bool {
        return self.set.load(.acquire);
    }
};

/// An asker, the client's end of it, and one thread that asks.
const Probe = struct {
    out: std.Io.Writer.Allocating,
    events: wire.Writer,
    stop: Flag = .{},
    asker: Asker,
    thread: std.Thread = undefined,
    came: anyerror!void = error.NotAsked,

    fn init(self: *Probe, timeout_ms: u32) !void {
        self.* = .{ .out = .init(testing.allocator), .events = undefined, .asker = undefined };
        self.events = .{
            .wire = .{ .alloc = testing.allocator, .out = &self.out.writer },
            .sid = "s",
            .cwd = if (@import("builtin").os.tag == .windows) "C:\\work" else "/work",
        };
        self.asker = .{ .alloc = testing.allocator, .events = &self.events, .turn = &self.stop.cancel_src, .timeout_ms = timeout_ms };
        try self.events.push(.{ .provider = .{ .tool_call = .{ .id = "t", .name = "bash", .args = "{\"command\":\"ls\"}" } } });
    }

    fn deinit(self: *Probe) void {
        self.asker.deinit();
        self.events.deinit();
        self.out.deinit();
    }

    fn ask(self: *Probe, call_id: []const u8) void {
        self.came = self.asker.approver.ask(.{
            .text = "Run bash `ls`?",
            .summary = "bash `ls`",
            .call = .{ .id = call_id, .name = "bash", .args = "{\"command\":\"ls\"}" },
            .args = .{ .bash = .{ .cmd = "ls" } },
        });
    }

    /// Asks on a thread of its own and comes back when the question waits.
    fn start(self: *Probe) !void {
        const before = self.asker.count;
        self.thread = try std.Thread.spawn(.{}, ask, .{ self, "t" });
        while (true) {
            self.asker.mu.lockUncancelable(iog.get());
            const waits = self.asker.count > before and self.asker.waiting != null;
            self.asker.mu.unlock(iog.get());
            if (waits) return;
            try iog.sleepNs(std.time.ns_per_ms);
        }
    }

    fn answer(self: *Probe, arena: std.mem.Allocator, id: []const u8, result: []const u8) !Outcome {
        return self.asker.answer(.{ .string = id }, try std.json.parseFromSliceLeaky(Value, arena, result, .{}));
    }
};

test "PZZ-18 an answer ends only the question with its id, once, and only as an option pz offered" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { result: []const u8, want: anyerror!void };
    for ([_]Case{
        .{ .result = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow-once\"}}", .want = {} },
        .{ .result = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject\"}}", .want = error.ApprovalDenied },
        .{ .result = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}}", .want = error.ApprovalRequired },
        .{ .result = "{\"outcome\":{\"outcome\":\"selected\"}}", .want = error.ApprovalRequired },
        .{ .result = "{\"outcome\":{\"outcome\":\"allowed\",\"optionId\":\"allow-once\"}}", .want = error.ApprovalRequired },
        .{ .result = "{\"outcome\":{\"optionId\":\"allow-once\"}}", .want = error.ApprovalRequired },
        .{ .result = "{\"outcome\":null}", .want = error.ApprovalRequired },
        .{ .result = "[]", .want = error.ApprovalRequired },
        .{ .result = "null", .want = error.ApprovalRequired },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.result});
        var probe: Probe = undefined;
        try probe.init(0);
        defer probe.deinit();
        const yes = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow-once\"}}";
        try testing.expectEqual(Outcome.unknown, try probe.answer(arena, "s#1", yes));
        try probe.start();
        const others = [_]Outcome{ try probe.answer(arena, "s#2", yes), try probe.answer(arena, "", yes), probe.asker.answer(.{ .integer = 1 }, null), probe.asker.answer(null, null) };
        const first = try probe.answer(arena, "s#1", case.result);
        const second = try probe.answer(arena, "s#1", yes);
        probe.thread.join();
        for (others) |got| try testing.expectEqual(Outcome.unknown, got);
        try testing.expectEqual(Outcome.taken, first);
        try testing.expectEqual(Outcome.unknown, second);
        try testing.expectEqual(case.want, probe.came);
        try schema.expectLines(testing.allocator, probe.out.written());
    }
}

test "PZZ-18 the end of the turn wins over a yes, a cancelled outcome allows nothing by itself, and the limit is a no" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const yes = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow-session\"}}";
    {
        var probe: Probe = undefined;
        try probe.init(0);
        defer probe.deinit();
        try probe.start();
        const said = try probe.answer(arena, "s#1", "{\"outcome\":{\"outcome\":\"cancelled\"}}");
        probe.stop.set.store(true, .release);
        _ = try probe.answer(arena, "s#1", yes);
        probe.thread.join();
        try testing.expectEqual(Outcome.cancelled, said);
        try testing.expectEqual(@as(anyerror!void, error.Canceled), probe.came);
        try testing.expectEqual(@as(u32, 0), probe.asker.granted.count());
        try testing.expect(std.mem.indexOf(u8, probe.out.written(), "$/cancel_request") == null);
    }
    var probe: Probe = undefined;
    try probe.init(1);
    defer probe.deinit();
    probe.ask("t");
    try testing.expectEqual(@as(anyerror!void, error.ApprovalUnanswered), probe.came);
    try testing.expect(std.mem.endsWith(u8, probe.out.written(), "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":\"s#1\"}}\n"));
    try testing.expectEqual(Outcome.unknown, try probe.answer(arena, "s#1", yes));
    // The client was never told about this call, so it cannot be asked.
    probe.ask("other");
    try testing.expectEqual(@as(anyerror!void, error.ApprovalRequired), probe.came);
}

test "PZZ-18 for the session means the same command, the same file or the same call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Args = core.tools.Call.Args;
    const Case = struct { name: []const u8 = "bash", raw: []const u8 = "{}", args: Args, file: ?[]const u8 = null };
    const keyOf = struct {
        fn get(a: std.mem.Allocator, case: Case) ![]const u8 {
            return (try grantAlloc(a, .{ .id = "t", .name = case.name, .args = case.raw }, case.args, case.file)).?;
        }
    }.get;
    const command = try keyOf(arena, .{ .args = .{ .bash = .{ .cmd = "git status" } } });
    // Another time limit is the same command.
    try testing.expectEqualStrings(command, try keyOf(arena, .{ .raw = "{\"timeout\":9}", .args = .{ .bash = .{ .cmd = "git status", .pi_timeout_s = 9 } } }));
    const file = try keyOf(arena, .{ .name = "edit", .raw = "{\"a\":1}", .args = .{ .edit = .{ .path = "x", .edits = &.{} } }, .file = "/w/x" });
    try testing.expectEqualStrings(file, try keyOf(arena, .{ .name = "write", .raw = "{\"b\":1}", .args = .{ .write = .{ .path = "./x", .content = "" } }, .file = "/w/x" }));
    // Each of these is something else.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const u8{
        command,
        file,
        try keyOf(arena, .{ .args = .{ .bash = .{ .cmd = "git status " } } }),
        try keyOf(arena, .{ .args = .{ .bash = .{ .cmd = "git status; rm x" } } }),
        try keyOf(arena, .{ .name = "powershell", .args = .{ .bash = .{ .cmd = "git status", .pi_powershell = true } } }),
        try keyOf(arena, .{ .raw = "{\"cmd\":\"git status\",\"cwd\":\"/b\"}", .args = .{ .bash = .{ .cmd = "git status", .cwd = "/b" } } }),
        try keyOf(arena, .{ .raw = "{\"cmd\":\"git status\",\"cwd\":\"/c\"}", .args = .{ .bash = .{ .cmd = "git status", .cwd = "/c" } } }),
        try keyOf(arena, .{ .name = "write", .args = .{ .write = .{ .path = "x", .content = "" } }, .file = "/w/y" }),
        try keyOf(arena, .{ .name = "mcp__s__t", .raw = "{\"a\":1}", .args = .{ .mcp = .{ .server = "s", .tool = "t" } } }),
        try keyOf(arena, .{ .name = "mcp__s__t", .raw = "{\"a\":2}", .args = .{ .mcp = .{ .server = "s", .tool = "t" } } }),
        try keyOf(arena, .{ .name = "web_search", .raw = "{\"a\":1}", .args = .{ .plugin = .{ .name = "web_search" } } }),
    }) |key| try testing.expect(!(try seen.getOrPut(arena, key)).found_existing);
    // A file nobody can place has no such answer.
    try testing.expect(try grantAlloc(arena, .{ .id = "t", .name = "write", .args = "{}" }, .{ .write = .{ .path = "x", .content = "" } }, null) == null);
}
