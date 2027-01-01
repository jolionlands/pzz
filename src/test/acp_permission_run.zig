//! pz asks an ACP client for permission, over real pipes: what each answer does, what no answer
//! does, and the races between an answer, a cancel, a change of the mode and the end.
//!
//! Each command of a test leaves a file, so what counts is what ran and not what pz says.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");
const acp_run = @import("acp_run.zig");
const Reply = acp_run.Reply;
const Value = std.json.Value;

/// A request for permission, as the client got it.
const Question = struct {
    line: []const u8,
    id: []const u8,
    call: Value,
    options: []const Value,

    fn field(self: Question, name: []const u8) ?[]const u8 {
        const value = self.call.object.get(name) orelse return null;
        return value.string;
    }

    /// The text of the question.
    fn text(self: Question) []const u8 {
        return self.call.object.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string;
    }

    fn expectOptions(self: Question, comptime want: []const []const u8) !void {
        try testing.expectEqual(want.len, self.options.len);
        for (want, self.options) |id, option| try testing.expectEqualStrings(id, option.object.get("optionId").?.string);
    }
};

const all_options = [_][]const u8{ "allow-once", "allow-session", "reject" };

const Fixture = struct {
    pz: acp_run.Client,
    arena: std.mem.Allocator,
    sid: []const u8,

    fn start(self: *Fixture, arena: std.mem.Allocator, options: acp_run.Options) !void {
        self.arena = arena;
        try self.pz.start(arena, options);
        errdefer self.pz.deinit();
        self.sid = try self.pz.newSession(1, "one");
    }

    fn deinit(self: *Fixture) void {
        self.pz.deinit();
    }

    fn question(self: *Fixture) !Question {
        const line = try self.pz.until("\"method\":\"session/request_permission\"");
        const message = try std.json.parseFromSliceLeaky(Value, self.arena, line, .{});
        const params = message.object.get("params").?.object;
        return .{ .line = line, .id = message.object.get("id").?.string, .call = params.get("toolCall").?, .options = params.get("options").?.array.items };
    }

    fn select(self: *Fixture, id: []const u8, option: []const u8) !void {
        const Outcome = struct { outcome: []const u8 = "selected", optionId: []const u8 };
        try self.result(id, .{ .outcome = Outcome{ .optionId = option } });
    }

    fn result(self: *Fixture, id: []const u8, value: anytype) !void {
        try self.pz.send(try std.fmt.allocPrint(self.arena, "{f}", .{std.json.fmt(.{ .jsonrpc = "2.0", .id = id, .result = value }, .{})}));
    }

    fn setMode(self: *Fixture, id: u32, mode: []const u8) !void {
        try self.pz.request(id, "session/set_mode", .{ .sessionId = self.sid, .modeId = mode });
    }

    fn expectModeSet(self: *Fixture, id: u32) !void {
        const answer = try self.pz.answerOf(id);
        try testing.expectEqual(@as(usize, 0), (answer.object.get("result") orelse return error.ModeRefused).object.count());
    }

    /// What the commands have left in the folder of the session.
    fn expectRan(self: *Fixture, want: []const u8) !void {
        const got = self.pz.tmp.dir.readFileAlloc(iog.get(), "one/ran", self.arena, .unlimited) catch "";
        try testing.expectEqualStrings(want, got);
    }

    fn questions(self: *Fixture) usize {
        return std.mem.count(u8, self.pz.log.items, "\"method\":\"session/request_permission\"");
    }

    /// Ends the agent, and wants the model to have read `needle` in its request number `n`.
    fn expectRead(self: *Fixture, n: usize, needle: []const u8) !void {
        errdefer std.debug.print("ACP: request {d} of the model:\n{s}\n", .{ n, self.pz.server.request(n) });
        try testing.expect(std.mem.indexOf(u8, self.pz.server.request(n), needle) != null);
    }
};

/// A command that leaves its word in the file `ran`.
fn say(comptime id: []const u8, comptime word: []const u8) Reply.Call {
    return .{ .id = id, .args = "{\"command\":\"echo " ++ word ++ " >> ran\"}" };
}

const done: Reply = .{ .text = "done" };
const ask_args: []const []const u8 = &.{ "--permission-mode", "ask" };

test "PZZ-18 run: allow once runs the one call, and the same command asks again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fx: Fixture = undefined;
    try fx.start(arena_state.allocator(), .{ .args = ask_args, .replies = &.{ .{ .call = say("a", "one") }, .{ .call = say("b", "one") }, done } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const first = try fx.question();
    // The client knows the call already. It waits, and the client has all of the command.
    try testing.expectEqualStrings("a", first.field("toolCallId").?);
    try testing.expectEqualStrings("bash: echo one >> ran", first.field("title").?);
    try testing.expectEqualStrings("execute", first.field("kind").?);
    try testing.expectEqualStrings("pending", first.field("status").?);
    try testing.expectEqualStrings("echo one >> ran", first.call.object.get("rawInput").?.object.get("command").?.string);
    try testing.expectEqualStrings("Run bash `echo one >> ran`? The permission mode is \"ask\".", first.text());
    try first.expectOptions(&all_options);
    try fx.expectRan("");
    try fx.select(first.id, "allow-once");
    _ = try fx.pz.until("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"a\",\"status\":\"in_progress\"}");
    const second = try fx.question();
    try testing.expectEqualStrings("b", second.field("toolCallId").?);
    try testing.expect(!std.mem.eql(u8, first.id, second.id));
    try fx.expectRan("one\n");
    try fx.select(second.id, "reject");
    try fx.pz.expectStop(2, "end_turn");
    try fx.expectRan("one\n");
    try fx.pz.finish();
    try fx.expectRead(2, "approval denied: the person was asked and did not approve bash `echo one >> ran`");
}

test "PZZ-18 run: allow for the session holds for the same command and no other" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fx: Fixture = undefined;
    try fx.start(arena_state.allocator(), .{
        .args = ask_args,
        .replies = &.{
            .{ .call = say("a", "one") },
            // The time limit is not part of the command.
            .{ .call = .{ .id = "b", .args = "{\"command\":\"echo one >> ran\",\"timeout\":30}" } },
            // It begins like the one that was allowed.
            .{ .call = .{ .id = "c", .args = "{\"command\":\"echo one >> ran; echo more >> ran\"}" } },
            done,
            .{ .call = say("d", "one") },
            done,
        },
    });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const first = try fx.question();
    try testing.expectEqualStrings("Allow this command for the session", first.options[1].object.get("name").?.string);
    try fx.select(first.id, "allow-session");
    const other = try fx.question();
    try testing.expectEqualStrings("c", other.field("toolCallId").?);
    try fx.expectRan("one\none\n");
    try fx.select(other.id, "reject");
    try fx.pz.expectStop(2, "end_turn");
    // The session is more than the prompt.
    try fx.pz.prompt(3, fx.sid, "again");
    try fx.pz.expectStop(3, "end_turn");
    try fx.expectRan("one\none\none\n");
    try testing.expectEqual(@as(usize, 2), fx.questions());
    // Another session has allowed nothing.
    try fx.pz.finish();
}

test "PZZ-18 run: allow for the session holds for changes of the same file, by where it really is" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: Fixture = undefined;
    try fx.start(arena, .{ .args = ask_args, .replies = &.{
        .{ .call = .{ .id = "a", .name = "write", .args = "{\"path\":\"x.txt\",\"content\":\"1\"}" } },
        .{ .call = .{ .id = "b", .name = "edit", .args = "{\"path\":\"./x.txt\",\"edits\":[{\"oldText\":\"1\",\"newText\":\"2\"}]}" } },
        .{ .call = .{ .id = "c", .name = "write", .args = "{\"path\":\"link.txt\",\"content\":\"3\"}" } },
        .{ .call = .{ .id = "d", .name = "write", .args = "{\"path\":\"y.txt\",\"content\":\"4\"}" } },
        done,
    } });
    defer fx.deinit();
    try fx.pz.tmp.dir.symLink(iog.get(), "x.txt", "one/link.txt", .{});
    try fx.pz.prompt(2, fx.sid, "go");
    const first = try fx.question();
    const file = try fx.pz.path("one/x.txt");
    try testing.expectEqualStrings(file, first.call.object.get("locations").?.array.items[0].object.get("path").?.string);
    try testing.expect(std.mem.indexOf(u8, first.text(), file) != null);
    try testing.expectEqualStrings("edit", first.field("kind").?);
    try fx.select(first.id, "allow-session");
    const other = try fx.question();
    try testing.expectEqualStrings("d", other.field("toolCallId").?);
    try testing.expectEqualStrings("3", try fx.pz.tmp.dir.readFileAlloc(iog.get(), "one/x.txt", arena, .unlimited));
    try fx.select(other.id, "reject");
    try fx.pz.expectStop(2, "end_turn");
    try testing.expectError(error.FileNotFound, fx.pz.tmp.dir.access(iog.get(), "one/y.txt", .{}));
    try fx.pz.finish();
}

test "PZZ-18 run: a cancel while a question waits ends the turn, runs nothing, and a late yes changes nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The protocol wants both, in this order. Some clients send only one of them.
    for ([_]enum { cancel_then_outcome, only_cancel, only_outcome, yes_after_cancel }{ .cancel_then_outcome, .only_cancel, .only_outcome, .yes_after_cancel }) |how| {
        errdefer std.debug.print("ACP: how = {t}\n", .{how});
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var fx: Fixture = undefined;
        try fx.start(arena_state.allocator(), .{ .args = ask_args, .replies = &.{ .{ .call = say("a", "one") }, .{ .call = say("a", "two") }, done } });
        defer fx.deinit();
        try fx.pz.prompt(2, fx.sid, "go");
        const asked = try fx.question();
        if (how != .only_outcome) try fx.pz.cancel(fx.sid);
        switch (how) {
            .cancel_then_outcome, .only_outcome => try fx.result(asked.id, .{ .outcome = .{ .outcome = "cancelled" } }),
            .yes_after_cancel => try fx.select(asked.id, "allow-session"),
            .only_cancel => {},
        }
        _ = try fx.pz.until("\"toolCallId\":\"a\",\"status\":\"failed\"");
        try fx.pz.expectStop(2, "cancelled");
        // Now nothing waits for it.
        try fx.select(asked.id, "allow-session");
        try fx.pz.prompt(3, fx.sid, "once more");
        const next = try fx.question();
        // The old id is not the new question's, although the model used its call id again.
        try fx.select(asked.id, "allow-once");
        try testing.expectEqualStrings("a#2", next.field("toolCallId").?);
        try fx.select(next.id, "allow-once");
        try fx.pz.expectStop(3, "end_turn");
        try fx.expectRan("two\n");
        try testing.expectEqual(@as(usize, 2), fx.questions());
        try testing.expect(std.mem.indexOf(u8, fx.pz.log.items, "$/cancel_request") == null);
        try fx.pz.finish();
    }
}

test "PZZ-18 run: no answer within the limit is a no with its reason, and a late yes changes nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: Fixture = undefined;
    try fx.start(arena, .{ .args = ask_args, .files = &.{.{ "one/.pz/settings.json", "{\"rpcUiTimeoutMs\":300}" }}, .replies = &.{ .{ .call = say("a", "one") }, done, .{ .call = say("b", "one") }, done } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const asked = try fx.question();
    // The client can take the question off the screen.
    _ = try fx.pz.until(try std.fmt.allocPrint(arena, "\"method\":\"$/cancel_request\",\"params\":{{\"requestId\":\"{s}\"}}", .{asked.id}));
    try fx.pz.expectStop(2, "end_turn");
    try fx.select(asked.id, "allow-session");
    try fx.pz.prompt(3, fx.sid, "again");
    const second = try fx.question();
    try fx.select(second.id, "reject");
    try fx.pz.expectStop(3, "end_turn");
    try fx.expectRan("");
    try fx.pz.finish();
    try fx.expectRead(1, "approval denied: the person was asked about bash `echo one >> ran` and nobody answered in time");
}

test "PZZ-18 run: only the first answer with the id of the question counts, and only an option pz offered" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: Fixture = undefined;
    try fx.start(arena, .{ .args = ask_args, .replies = &.{
        .{ .call = say("a", "a") }, .{ .call = say("b", "b") }, .{ .call = say("c", "c") }, .{ .call = say("d", "d") }, .{ .call = say("e", "e") }, done,
    } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const a = try fx.question();
    for ([_][]const u8{ "nobody", "nobody#1", try std.fmt.allocPrint(arena, "{s}#99", .{fx.sid}), fx.sid, "" }) |id| try fx.select(id, "allow-once");
    try fx.pz.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow-once\"}}}");
    // A no stays a no.
    try fx.select(a.id, "reject");
    try fx.select(a.id, "allow-once");
    const b = try fx.question();
    try fx.expectRan("");
    try fx.select(b.id, "allow-once");
    try fx.select(b.id, "reject");
    const c = try fx.question();
    try fx.expectRan("b\n");
    try fx.select(c.id, "allow-everything");
    const d = try fx.question();
    try fx.result(d.id, .{ .outcome = "allow-once" });
    const e = try fx.question();
    // A client without the method.
    try fx.pz.send(try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{e.id}));
    try fx.pz.expectStop(2, "end_turn");
    try fx.expectRan("b\n");
    try fx.pz.finish();
    for ([_]usize{ 3, 4, 5 }) |n| try fx.expectRead(n, "there is no person to ask");
}

test "PZZ-18 run: questions of one batch wait side by side, each for the answer with its own id" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fx: Fixture = undefined;
    try fx.start(arena_state.allocator(), .{ .args = ask_args, .replies = &.{ .{ .call = say("a", "a"), .also = &.{ say("b", "b"), say("c", "c") } }, done } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    var asked: [3]Question = undefined;
    for (0..asked.len) |_| {
        const q = try fx.question();
        asked[q.field("toolCallId").?[0] - 'a'] = q;
    }
    // Three questions are open. The last call is answered first.
    try fx.select(asked[2].id, "allow-once");
    // pz reports the results of a batch together, so the file says that it ran.
    for (0..1000) |_| {
        if (fx.pz.tmp.dir.access(iog.get(), "one/ran", .{})) |_| break else |_| try iog.sleepNs(10 * std.time.ns_per_ms);
    }
    try fx.select(asked[0].id, "reject");
    try fx.select(asked[1].id, "allow-once");
    try fx.pz.expectStop(2, "end_turn");
    try fx.expectRan("c\nb\n");
    try testing.expect(std.mem.indexOf(u8, fx.pz.log.items, "\"toolCallId\":\"a\",\"status\":\"failed\"") != null);
    try fx.pz.finish();
}

test "PZZ-18 run: two sessions ask at the same time, and an answer reaches the one that asked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: Fixture = undefined;
    // Both models say the same, so it does not matter which of them asks first.
    try fx.start(arena, .{ .args = ask_args, .replies = &.{ .{ .call = say("a", "one") }, .{ .call = say("a", "one") }, done, done } });
    defer fx.deinit();
    const two = try fx.pz.newSession(3, "two");
    try fx.pz.prompt(4, fx.sid, "go");
    const first = try fx.question();
    try fx.pz.prompt(5, two, "go");
    const second = try fx.question();
    try testing.expect(std.mem.startsWith(u8, first.id, fx.sid) and std.mem.startsWith(u8, second.id, two));
    try fx.select(second.id, "allow-session");
    try fx.pz.expectStop(5, "end_turn");
    try fx.expectRan("");
    try testing.expectEqualStrings("one\n", try fx.pz.tmp.dir.readFileAlloc(iog.get(), "two/ran", arena, .unlimited));
    try fx.select(first.id, "reject");
    try fx.pz.expectStop(4, "end_turn");
    try fx.expectRan("");
    try fx.pz.finish();
}

test "PZZ-18 run: session/new names the modes, and set_mode changes what the next call asks, also in a turn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: Fixture = undefined;
    try fx.start(arena, .{ .replies = &.{
        .{ .call = say("a", "full") },                                                                           done,
        .{ .call = say("b", "ask") },                                                                            .{ .call = say("c", "raised") },
        done,                                                                                                    .{ .call = .{ .id = "d", .name = "write", .args = "{\"path\":\"in.txt\",\"content\":\"1\"}" } },
        .{ .call = .{ .id = "e", .name = "write", .args = "{\"path\":\"../two/out.txt\",\"content\":\"1\"}" } }, done,
    } });
    defer fx.deinit();
    // Without a setting a session asks nothing.
    try testing.expect(std.mem.indexOf(u8, fx.pz.log.items, "\"modes\":{\"currentModeId\":\"full\",\"availableModes\":[{\"id\":\"ask\",\"name\":\"Ask\",") != null);
    for ([_][]const u8{ "{\"id\":\"accept-edits\",\"name\":\"Accept edits\",", "{\"id\":\"full\",\"name\":\"Full\"," }) |mode| try testing.expect(std.mem.indexOf(u8, fx.pz.log.items, mode) != null);
    try fx.pz.prompt(2, fx.sid, "go");
    try fx.pz.expectStop(2, "end_turn");
    try fx.expectRan("full\n");
    try testing.expectEqual(@as(usize, 0), fx.questions());

    try fx.setMode(3, "ask");
    try fx.expectModeSet(3);
    try fx.pz.prompt(4, fx.sid, "go");
    const asked = try fx.question();
    // The turn runs. The mode is answered at once, the open question stays, the next call asks no more.
    try fx.setMode(5, "full");
    try fx.expectModeSet(5);
    try fx.expectRan("full\n");
    try fx.select(asked.id, "allow-once");
    try fx.pz.expectStop(4, "end_turn");
    try fx.expectRan("full\nask\nraised\n");
    try testing.expectEqual(@as(usize, 1), fx.questions());

    try fx.setMode(6, "accept-edits");
    try fx.expectModeSet(6);
    try fx.pz.prompt(7, fx.sid, "go");
    const outside = try fx.question();
    try testing.expectEqualStrings("e", outside.field("toolCallId").?);
    try fx.select(outside.id, "reject");
    try fx.pz.expectStop(7, "end_turn");
    try fx.pz.tmp.dir.access(iog.get(), "one/in.txt", .{});
    try testing.expectError(error.FileNotFound, fx.pz.tmp.dir.access(iog.get(), "two/out.txt", .{}));

    try fx.setMode(8, "yolo");
    try fx.pz.expectError(8, -32602, "There is no such mode. The modes are ask, accept-edits, full.");
    try fx.pz.request(9, "session/set_mode", .{ .sessionId = fx.sid });
    try fx.pz.expectError(9, -32602, "modeId must be a string.");
    try fx.pz.request(10, "session/set_mode", .{ .sessionId = "gone", .modeId = "ask" });
    try fx.pz.expectError(10, -32002, "There is no such session.");
    try fx.pz.finish();
}

test "PZZ-18 run: a client that goes away while a question waits ends the turn and runs nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |closes| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var fx: Fixture = undefined;
        try fx.start(arena_state.allocator(), .{ .args = ask_args, .replies = &.{ .{ .call = say("a", "one"), .also = &.{say("b", "two")} }, done } });
        defer fx.deinit();
        try fx.pz.prompt(2, fx.sid, "go");
        _ = try fx.question();
        _ = try fx.question();
        if (closes) {
            try fx.pz.finish();
            try testing.expect(std.mem.endsWith(u8, fx.pz.log.items, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"stopReason\":\"cancelled\"}}\n"));
        } else {
            // The session's process is the other end of this pipe, and it ends when the process does.
            try std.posix.kill(fx.pz.child.id.?, .KILL);
            while (fx.pz.reader.interface.takeDelimiterExclusive('\n')) |_| fx.pz.reader.interface.toss(1) else |err| try testing.expectEqual(error.EndOfStream, err);
        }
        try fx.expectRan("");
        try testing.expectEqual(@as(usize, 1), fx.pz.server.requestCount());
    }
}

/// pz's own configuration with one MCP server that writes down each call it gets.
fn mcpFiles(arena: std.mem.Allocator, record: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"docs\":{{\"command\":{f},\"args\":[\"--record\",{f}],\"exposure\":\"direct\",\"timeout\":20}}}}}}", .{
        std.json.fmt(try iog.realpathAlloc(arena, iog.cwd(), build_options.mcp_mock_server_path), .{}), std.json.fmt(record, .{}),
    });
}

test "PZZ-18 run: an MCP tool nobody approved asks the client and runs only on a yes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var record_dir = testing.tmpDir(.{});
    defer record_dir.cleanup();
    const record = try std.fs.path.join(arena, &.{ try iog.realpathAlloc(arena, record_dir.dir, "."), "calls" });
    const Say = struct {
        fn call(comptime id: []const u8, comptime text: []const u8) Reply {
            return .{ .call = .{ .id = id, .name = "mcp__docs__echo", .args = "{\"text\":\"" ++ text ++ "\"}" } };
        }
    };
    var fx: Fixture = undefined;
    // The mode is full: the approval of MCP tools is there in every mode.
    try fx.start(arena, .{ .files = &.{.{ "home/.pi/agent/mcp.json", try mcpFiles(arena, record) }}, .replies = &.{
        Say.call("a", "first"), Say.call("b", "second"), Say.call("c", "second"), Say.call("d", "third"), done,
    } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const a = try fx.question();
    try testing.expectEqualStrings("a", a.field("toolCallId").?);
    try testing.expectEqualStrings("Run the tool echo of the MCP server docs? Nobody has approved it yet. Arguments: {\"text\":\"first\"}", a.text());
    try a.expectOptions(&all_options);
    try testing.expectError(error.FileNotFound, record_dir.dir.access(iog.get(), "calls", .{}));
    try fx.select(a.id, "reject");
    const b = try fx.question();
    try testing.expectError(error.FileNotFound, record_dir.dir.access(iog.get(), "calls", .{}));
    try fx.select(b.id, "allow-session");
    // "c" is the same call, so the next question is that of "d".
    const d = try fx.question();
    try testing.expectEqualStrings("d", d.field("toolCallId").?);
    const calls = try record_dir.dir.readFileAlloc(iog.get(), "calls", arena, .unlimited);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, calls, "\n"));
    try testing.expect(std.mem.indexOf(u8, calls, "first") == null);
    try fx.pz.cancel(fx.sid);
    try fx.pz.expectStop(2, "cancelled");
    try testing.expectEqual(calls.len, (try record_dir.dir.readFileAlloc(iog.get(), "calls", arena, .unlimited)).len);
    try fx.pz.finish();
    try fx.expectRead(1, "mcp: tool not approved");
}

test "PZZ-18 run: an MCP question without an answer is a no, and the model reads why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var record_dir = testing.tmpDir(.{});
    defer record_dir.cleanup();
    const record = try std.fs.path.join(arena, &.{ try iog.realpathAlloc(arena, record_dir.dir, "."), "calls" });
    var fx: Fixture = undefined;
    try fx.start(arena, .{ .files = &.{
        .{ "home/.pi/agent/mcp.json", try mcpFiles(arena, record) },
        .{ "one/.pz/settings.json", "{\"rpcUiTimeoutMs\":300}" },
    }, .replies = &.{ .{ .call = .{ .name = "mcp__docs__echo", .args = "{\"text\":\"x\"}" } }, done } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    _ = try fx.question();
    try fx.pz.expectStop(2, "end_turn");
    try testing.expectError(error.FileNotFound, record_dir.dir.access(iog.get(), "calls", .{}));
    try fx.pz.finish();
    try fx.expectRead(1, "mcp: tool not approved: the person was asked and nobody answered in time");
}

test "PZZ-18 run: native pz asks the client before a shell command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const Shell = struct {
        fn call(comptime id: []const u8, comptime word: []const u8) Reply {
            return .{ .call = .{ .id = id, .args = "{\"cmd\":\"echo " ++ word ++ " >> ran\"}" } };
        }
    };
    var fx: Fixture = undefined;
    try fx.start(arena_state.allocator(), .{ .native = true, .args = &.{ "--native", "--provider", "anthropic", "--model", "claude-sonnet-4-5" }, .replies = &.{
        Shell.call("a", "one"), Shell.call("b", "one"), Shell.call("c", "two"), done, Shell.call("d", "three"), done,
    } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const a = try fx.question();
    try testing.expectEqualStrings("Run bash `echo one >> ran`? This action was derived from untrusted input.", a.text());
    try fx.select(a.id, "allow-session");
    const c = try fx.question();
    try testing.expectEqualStrings("c", c.field("toolCallId").?);
    try fx.expectRan("one\none\n");
    try fx.select(c.id, "reject");
    try fx.pz.expectStop(2, "end_turn");
    try fx.pz.prompt(3, fx.sid, "go");
    _ = try fx.question();
    try fx.pz.cancel(fx.sid);
    try fx.pz.expectStop(3, "cancelled");
    try fx.expectRan("one\none\n");
    try fx.pz.finish();
    try fx.expectRead(3, "approval denied: bash `echo two >> ran`");
}

test "PZZ-18 run: a plugin tool's own confirmation asks the client, and a no keeps it from running" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fx: Fixture = undefined;
    try fx.start(arena_state.allocator(), .{ .files = &.{.{ "home/.pi/agent/extensions/ssh_run.ts", "// ssh_run\n" }}, .replies = &.{
        .{ .call = .{ .name = "ssh_run", .args = "{\"host\":\"nowhere.invalid\",\"command\":\"rm -rf /srv/x\"}" } }, done,
    } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const asked = try fx.question();
    try testing.expectEqualStrings("t1", asked.field("toolCallId").?);
    try testing.expect(std.mem.indexOf(u8, asked.text(), "rm -rf /srv/x") != null);
    // It asks before each effect, so there is no yes for the session.
    try asked.expectOptions(&.{ "allow-once", "reject" });
    try fx.select(asked.id, "reject");
    try fx.pz.expectStop(2, "end_turn");
    try fx.pz.finish();
    try fx.expectRead(1, "Cancelled by user: ssh nowhere.invalid");
}

test "PZZ-18 run: a call a script makes is asked about at the script, with the whole command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fx: Fixture = undefined;
    try fx.start(arena_state.allocator(), .{ .args = &.{ "--permission-mode", "ask", "--tools", "bash,codemode" }, .replies = &.{
        .{ .call = .{ .id = "s", .name = "codemode", .args = "{\"code\":\"await tools.bash({command:'echo one >> ran'}); try { await tools.bash({command:'echo two >> ran'}) } catch (e) {}; text('over')\"}" } }, done,
    } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    const first = try fx.question();
    try testing.expectEqualStrings("s", first.field("toolCallId").?);
    try testing.expectEqualStrings("bash `echo one >> ran`", first.field("title").?);
    try testing.expect(std.mem.indexOf(u8, first.text(), "echo one >> ran") != null);
    // The input is still that of the script.
    try testing.expect(first.call.object.get("rawInput") == null);
    try fx.select(first.id, "allow-once");
    const second = try fx.question();
    // In between the call had its own title again.
    try testing.expect(std.mem.indexOf(u8, fx.pz.log.items, "\"toolCallId\":\"s\",\"title\":\"codemode\",\"status\":\"in_progress\"") != null);
    try fx.select(second.id, "reject");
    try fx.pz.expectStop(2, "end_turn");
    try fx.expectRan("one\n");
    try fx.pz.finish();
}

test "PZZ-18 run: a session that dies leaves neither its prompt nor a set_mode without an answer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fx: Fixture = undefined;
    // The command holds the session's process still, so the change of the mode is open when it dies.
    try fx.start(arena_state.allocator(), .{ .replies = &.{
        .{ .call = .{ .args = "{\"command\":\"p=$PPID; kill -STOP $p; echo still >> ran; sleep 1; kill -KILL $p\"}" } },
    } });
    defer fx.deinit();
    try fx.pz.prompt(2, fx.sid, "go");
    for (0..1000) |_| {
        if (fx.pz.tmp.dir.access(iog.get(), "one/ran", .{})) |_| break else |_| try iog.sleepNs(10 * std.time.ns_per_ms);
    }
    try fx.setMode(3, "ask");
    try fx.pz.expectError(3, -32603, "The session's process ended.");
    try fx.pz.expectError(2, -32603, "The session's process ended.");
    try fx.setMode(4, "ask");
    const answer = try fx.pz.answerOf(4);
    try testing.expectEqual(@as(i64, -32002), answer.object.get("error").?.object.get("code").?.integer);
    try fx.pz.finish();
}
