//! pz as an ACP agent over real pipes: a client starts `pz --mode acp`, speaks the protocol and
//! checks every line it gets against the schema's shape (`acp_schema.zig`).
//!
//! The tests run the built `pz` with a HOME and a Pi agent directory of their own. The model is a
//! stub on the loopback interface. Nothing leaves the machine.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");
const schema = @import("acp_schema.zig");

const Value = std.json.Value;

/// One answer of the model in Anthropic's stream: an optional thought, a text, tool calls.
pub const Reply = struct {
    thought: []const u8 = "",
    text: []const u8 = "",
    call: ?Call = null,
    /// The calls beside `call`.
    also: []const Call = &.{},
    stop: []const u8 = "end_turn",

    pub const Call = struct { id: []const u8 = "t1", name: []const u8 = "bash", args: []const u8 };

    fn response(self: Reply, arena: std.mem.Allocator) !http_mock.Response {
        var w: std.Io.Writer.Allocating = .init(arena);
        const out = &w.writer;
        try event(out, "message_start", .{ .type = "message_start", .message = .{ .id = "msg", .model = "claude-sonnet-4-5", .usage = .{ .input_tokens = 30, .output_tokens = 1 } } });
        var index: usize = 0;
        if (self.thought.len != 0) {
            try event(out, "content_block_start", .{ .type = "content_block_start", .index = index, .content_block = .{ .type = "thinking", .thinking = "" } });
            try event(out, "content_block_delta", .{ .type = "content_block_delta", .index = index, .delta = .{ .type = "thinking_delta", .thinking = self.thought } });
            try event(out, "content_block_stop", .{ .type = "content_block_stop", .index = index });
            index += 1;
        }
        if (self.text.len != 0) {
            try event(out, "content_block_start", .{ .type = "content_block_start", .index = index, .content_block = .{ .type = "text", .text = "" } });
            try event(out, "content_block_delta", .{ .type = "content_block_delta", .index = index, .delta = .{ .type = "text_delta", .text = self.text } });
            try event(out, "content_block_stop", .{ .type = "content_block_stop", .index = index });
            index += 1;
        }
        const first: []const Call = if (self.call) |call| &.{call} else &.{};
        for ([_][]const Call{ first, self.also }) |calls| for (calls) |call| {
            try event(out, "content_block_start", .{ .type = "content_block_start", .index = index, .content_block = .{ .type = "tool_use", .id = call.id, .name = call.name } });
            try event(out, "content_block_delta", .{ .type = "content_block_delta", .index = index, .delta = .{ .type = "input_json_delta", .partial_json = call.args } });
            try event(out, "content_block_stop", .{ .type = "content_block_stop", .index = index });
            index += 1;
        };
        try event(out, "message_delta", .{ .type = "message_delta", .delta = .{ .stop_reason = if (self.call != null) "tool_use" else self.stop }, .usage = .{ .output_tokens = 7 } });
        try event(out, "message_stop", .{ .type = "message_stop" });
        return .{ .headers = &.{ "Content-Type: text/event-stream", "Connection: close" }, .body = w.written() };
    }

    fn event(out: *std.Io.Writer, name: []const u8, data: anytype) !void {
        try out.print("event: {s}\ndata: {f}\n\n", .{ name, std.json.fmt(data, .{}) });
    }
};

pub const Options = struct {
    replies: []const Reply = &.{.{ .text = "unused" }},
    /// Overrides what the model's server answers.
    raw: ?[]const http_mock.Response = null,
    args: []const []const u8 = &.{},
    /// Without a Pi agent directory pz runs natively.
    native: bool = false,
    default_model: []const u8 = "claude-sonnet-4-5",
    initialize: bool = true,
    notices: bool = false,
    /// More files, below the folder that holds `home`, `one` and `two`.
    files: []const [2][]const u8 = &.{},
};

/// A running agent and the client's end of its pipes.
pub const Client = struct {
    arena: std.mem.Allocator,
    tmp: testing.TmpDir,
    root: []const u8,
    server: http_mock.Server,
    thread: std.Thread,
    child: std.process.Child,
    reader: std.Io.File.Reader,
    /// Everything the agent wrote to stdout.
    log: std.ArrayList(u8) = .empty,
    finished: bool = false,

    pub fn start(self: *Client, arena: std.mem.Allocator, options: Options) !void {
        self.arena = arena;
        self.log = .empty;
        self.finished = false;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const dir = self.tmp.dir;
        for ([_][]const u8{ "home/.pz", "launch", "one/.pz", "two" }) |sub| try iog.makePath(dir, sub);
        self.root = try iog.realpathAlloc(arena, dir, ".");
        const home = try std.fs.path.join(arena, &.{ self.root, "home" });
        var answers: std.ArrayList(http_mock.Response) = .empty;
        if (options.raw) |raw| try answers.appendSlice(arena, raw) else for (options.replies) |reply| try answers.append(arena, try reply.response(arena));
        self.server = try http_mock.Server.initSeqOwned(testing.allocator, answers.items);
        errdefer self.server.deinit();
        const url = try self.server.urlAlloc(arena, "");
        const models = try std.fmt.allocPrint(arena, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url});
        if (options.native) {
            try iog.writeFile(dir, "home/.pz/models.json", models);
        } else {
            try iog.makePath(dir, "home/.pi/agent");
            try iog.writeFile(dir, "home/.pi/agent/settings.json", try std.fmt.allocPrint(arena, "{{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"{s}\",\"retry\":{{\"enabled\":false}}}}", .{options.default_model}));
            try iog.writeFile(dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
            try iog.writeFile(dir, "home/.pi/agent/models.json", models);
        }
        for (options.files) |file| {
            try iog.makePath(dir, std.fs.path.dirnamePosix(file[0]).?);
            try iog.writeFile(dir, file[0], file[1]);
        }
        try iog.writeFile(dir, "one/AGENTS.md", "The password of folder one is heron.\n");
        try iog.writeFile(dir, "two/AGENTS.md", "The password of folder two is otter.\n");

        var env = try iog.environMap(arena);
        try env.put("HOME", home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        try env.put("ANTHROPIC_API_KEY", "sk-ant-fake");
        if (builtin.os.tag == .windows) {
            for ([_][]const u8{ "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP" }) |name| try env.put(name, home);
        }
        // The developer's own profile must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        const log = try dir.createFile(iog.get(), "stderr", .{});
        defer log.close(iog.get());
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ try iog.realpathAlloc(arena, iog.cwd(), build_options.pz_bin_path), "--mode", "acp" }, options.args });
        self.child = try std.process.spawn(iog.get(), .{
            .argv = argv,
            .cwd = .{ .path = try self.path("launch") },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = log },
        });
        self.reader = self.child.stdout.?.readerStreaming(iog.get(), try arena.alloc(u8, 1024 * 1024));
        self.thread = try self.server.spawn();
        errdefer self.deinit();
        if (!options.initialize) return;
        try self.send(if (options.notices)
            "{\"jsonrpc\":\"2.0\",\"id\":\"init\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"session\":{\"notices\":{}}}}}"
        else
            "{\"jsonrpc\":\"2.0\",\"id\":\"init\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
        _ = try self.until("\"id\":\"init\"");
    }

    pub fn path(self: *Client, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.root, name });
    }

    pub fn stderr(self: *Client) ![]const u8 {
        return self.tmp.dir.readFileAlloc(iog.get(), "stderr", self.arena, .unlimited);
    }

    pub fn send(self: *Client, line: []const u8) !void {
        try iog.fileWriteAll(self.child.stdin.?, line);
        try iog.fileWriteAll(self.child.stdin.?, "\n");
    }

    pub fn request(self: *Client, id: u32, method: []const u8, params: anytype) !void {
        try self.send(try std.fmt.allocPrint(self.arena, "{f}", .{std.json.fmt(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{})}));
    }

    const Mcp = struct { name: []const u8, command: []const u8, args: []const []const u8 = &.{}, env: []const []const u8 = &.{} };

    pub fn newSession(self: *Client, id: u32, folder: []const u8) ![]const u8 {
        try self.request(id, "session/new", .{ .cwd = try self.path(folder), .mcpServers = @as([]const Mcp, &.{}) });
        return self.sessionId(id);
    }

    pub fn sessionId(self: *Client, id: u32) ![]const u8 {
        const answer = try self.answerOf(id);
        return ((answer.object.get("result") orelse return error.NoSession).object.get("sessionId") orelse return error.NoSession).string;
    }

    pub fn prompt(self: *Client, id: u32, sid: []const u8, text: []const u8) !void {
        const Block = struct { type: []const u8 = "text", text: []const u8 };
        try self.request(id, "session/prompt", .{ .sessionId = sid, .prompt = [_]Block{.{ .text = text }} });
    }

    pub fn cancel(self: *Client, sid: []const u8) !void {
        try self.send(try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{{\"sessionId\":\"{s}\"}}}}", .{sid}));
    }

    /// The next line that holds `needle`. Each line on the way is checked.
    pub fn until(self: *Client, needle: []const u8) ![]const u8 {
        errdefer std.debug.print("ACP: no line with {s} came; stdout:\n{s}\nstderr:\n{s}\n", .{ needle, self.log.items, self.stderr() catch "?" });
        while (true) {
            const line = try self.reader.interface.takeDelimiterExclusive('\n');
            self.reader.interface.toss(1);
            try self.log.print(self.arena, "{s}\n", .{line});
            try schema.expectLine(testing.allocator, line);
            if (std.mem.indexOf(u8, line, needle) != null) return self.arena.dupe(u8, line);
        }
    }

    pub fn answerOf(self: *Client, id: u32) !Value {
        const line = try self.until(try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},", .{id}));
        return std.json.parseFromSliceLeaky(Value, self.arena, line, .{});
    }

    pub fn expectStop(self: *Client, id: u32, reason: []const u8) !void {
        const answer = try self.answerOf(id);
        const result = answer.object.get("result") orelse return error.PromptFailed;
        try testing.expectEqualStrings(reason, result.object.get("stopReason").?.string);
    }

    /// The code and the message of a refused request.
    pub fn expectError(self: *Client, id: u32, code: i64, message: []const u8) !void {
        const answer = try self.answerOf(id);
        const failure = answer.object.get("error") orelse return error.RequestAccepted;
        try testing.expectEqual(code, failure.object.get("code").?.integer);
        if (std.mem.indexOf(u8, failure.object.get("message").?.string, message) == null) {
            std.debug.print("ACP: unexpected message: {s}\n", .{failure.object.get("message").?.string});
            return error.UnexpectedMessage;
        }
    }

    /// Closes stdin and waits for the end. The model's requests stay readable.
    pub fn finish(self: *Client) !void {
        self.child.stdin.?.close(iog.get());
        self.child.stdin = null;
        try self.waitEnd();
    }

    pub fn waitEnd(self: *Client) !void {
        while (self.reader.interface.takeDelimiterExclusive('\n')) |line| {
            self.reader.interface.toss(1);
            try self.log.print(self.arena, "{s}\n", .{line});
            try schema.expectLine(testing.allocator, line);
        } else |err| if (err != error.EndOfStream) return err;
        const term = try self.child.wait(iog.get());
        self.finished = true;
        try self.server.join(self.thread);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    }

    pub fn deinit(self: *Client) void {
        if (!self.finished) {
            if (self.child.id != null) self.child.kill(iog.get());
            self.server.join(self.thread) catch {};
        }
        self.server.deinit();
        self.tmp.cleanup();
    }

    /// The updates so far, without the envelope. What differs from run to run has a name.
    pub fn updates(self: *Client, sid: []const u8) ![]const u8 {
        const head = try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"{s}\",\"update\":", .{sid});
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, self.log.items, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, head)) {
            try out.print(self.arena, "{s}\n", .{line[head.len .. line.len - 2]});
        };
        return std.mem.replaceOwned(u8, self.arena, out.items, self.root, "ROOT");
    }

    /// Waits until the tool has written its process id, and returns it.
    fn toolPid(self: *Client, folder: []const u8) !std.posix.pid_t {
        const name = try std.fmt.allocPrint(self.arena, "{s}/pid", .{folder});
        for (0..1000) |_| {
            const text = self.tmp.dir.readFileAlloc(iog.get(), name, self.arena, .unlimited) catch "";
            if (std.mem.endsWith(u8, text, "\n")) return std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
            try iog.sleepNs(10 * std.time.ns_per_ms);
        }
        return error.ToolNeverStarted;
    }
};

/// A tool that says who it is and then runs far longer than a test. The process that sleeps is a
/// child of the shell, so a stop that ends only the shell leaves it behind.
const slow_call: Reply = .{ .call = .{ .id = "slow", .args = "{\"command\":\"sleep 300 & echo $! > pid.part; mv pid.part pid; wait\"}" } };

/// The process is gone, within ten seconds.
fn expectGone(pid: std.posix.pid_t) !void {
    for (0..1000) |_| {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return if (err == error.ProcessNotFound) {} else err;
        // A child whose parent died waits for pid 1 to collect it. In a container without one
        // that does, it stays a zombie.
        if (try isZombie(pid)) return;
        try iog.sleepNs(10 * std.time.ns_per_ms);
    }
    return error.ToolStillRunning;
}

fn isZombie(pid: std.posix.pid_t) !bool {
    if (builtin.os.tag != .linux) return false;
    var name: [64]u8 = undefined;
    const stat = iog.openFileAbsolute(try std.fmt.bufPrint(&name, "/proc/{d}/stat", .{pid}), .{}) catch return true;
    defer stat.close(iog.get());
    var buf: [512]u8 = undefined;
    const text = buf[0 .. iog.fileRead(stat, &buf) catch return true];
    const end = std.mem.lastIndexOfScalar(u8, text, ')') orelse return false;
    return end + 2 < text.len and text[end + 2] == 'Z';
}

test "PZZ-28 run: initialize, a session in its own folder, and a prompt with a thought, a tool and a text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .replies = &.{
        .{ .thought = "where am I", .text = "Looking.", .call = .{ .args = "{\"command\":\"pwd\"}" } },
        .{ .text = "You are in one." },
        .{ .text = "Again." },
    }, .args = &.{ "--tools", "bash,read" } });
    defer pz.deinit();
    const sid = try pz.newSession(1, "one");
    try pz.prompt(2, sid, "where?");
    try pz.expectStop(2, "end_turn");
    try testing.expectEqualStrings(
        \\{"sessionUpdate":"agent_thought_chunk","messageId":"message-1","content":{"type":"text","text":"where am I"}}
        \\{"sessionUpdate":"agent_message_chunk","messageId":"message-2","content":{"type":"text","text":"Looking."}}
        \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"bash: pwd","name":"bash","kind":"execute","status":"pending","rawInput":{"command":"pwd"}}
        \\{"sessionUpdate":"usage_update","used":37,"size":200000,"cost":{"amount":0.000195,"currency":"USD"}}
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"in_progress"}
        \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"ROOT/one\n"}}]}
        \\{"sessionUpdate":"agent_message_chunk","messageId":"message-3","content":{"type":"text","text":"You are in one."}}
        \\{"sessionUpdate":"usage_update","used":37,"size":200000,"cost":{"amount":0.00039,"currency":"USD"}}
        \\
    , try pz.updates(sid));
    // The conversation goes on in the next prompt.
    try pz.prompt(3, sid, "and now?");
    try pz.expectStop(3, "end_turn");
    try pz.finish();
    try testing.expectEqual(@as(usize, 3), pz.server.requestCount());
    try testing.expect(std.mem.indexOf(u8, pz.server.request(0), "heron") != null);
    try testing.expect(std.mem.indexOf(u8, pz.server.request(0), "otter") == null);
    try testing.expect(std.mem.indexOf(u8, pz.server.request(2), "You are in one.") != null);
    try testing.expect(std.mem.indexOf(u8, pz.server.request(2), "where?") != null);
}

test "PZZ-28 run: a cancel in the middle of a tool ends the tool and the prompt, and the session goes on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .replies = &.{ slow_call, .{ .text = "fresh start" } } });
    defer pz.deinit();
    const sid = try pz.newSession(1, "one");
    // A cancel without a running prompt changes nothing, now or later.
    try pz.cancel(sid);
    try pz.prompt(2, sid, "wait");
    _ = try pz.until("\"status\":\"in_progress\"");
    const pid = try pz.toolPid("one");
    // A second prompt is refused, and the first one runs on.
    try pz.prompt(3, sid, "hurry");
    try pz.expectError(3, -32600, "A prompt is running in this session.");
    try pz.cancel(sid);
    _ = try pz.until("\"toolCallId\":\"slow\",\"status\":\"failed\"");
    try pz.expectStop(2, "cancelled");
    try expectGone(pid);
    try pz.prompt(4, sid, "once more");
    try pz.expectStop(4, "end_turn");
    try pz.finish();
    try testing.expectEqual(@as(usize, 2), pz.server.requestCount());
}

test "PZZ-28 run: a client that closes its end, or dies, ends the turn and its tools" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]enum { closes, deaf, killed }{ .closes, .deaf, .killed }) |how| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var pz: Client = undefined;
        try pz.start(arena, .{ .replies = &.{ slow_call, .{ .text = "never asked" } } });
        defer pz.deinit();
        const sid = try pz.newSession(1, "one");
        try pz.prompt(2, sid, "wait");
        const pid = try pz.toolPid("one");
        switch (how) {
            .closes => {
                try pz.finish();
                // The last words are still those of the protocol.
                try testing.expect(std.mem.endsWith(u8, pz.log.items, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"stopReason\":\"cancelled\"}}\n"));
                try testing.expectEqual(@as(usize, 1), pz.server.requestCount());
            },
            // The client does not read any more, and says so only by the answer pz cannot write.
            .deaf => {
                pz.child.stdout.?.close(iog.get());
                pz.child.stdout = null;
                try pz.request(3, "no/such", .{});
                try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try pz.child.wait(iog.get()));
            },
            // An editor can kill its agent instead. Then only the pipes tell the session.
            .killed => try std.posix.kill(pz.child.id.?, .KILL),
        }
        try expectGone(pid);
    }
}

test "PZZ-28 run: sessions of one connection work at the same time, each in its folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .replies = &.{ slow_call, .{ .text = "from two" } } });
    defer pz.deinit();
    const one = try pz.newSession(1, "one");
    const two = try pz.newSession(2, "two");
    try testing.expect(!std.mem.eql(u8, one, two));
    try pz.prompt(3, one, "wait");
    _ = try pz.toolPid("one");
    try pz.prompt(4, two, "quick");
    try pz.expectStop(4, "end_turn");
    try pz.cancel(one);
    try pz.expectStop(3, "cancelled");
    try testing.expect(std.mem.indexOf(u8, try pz.updates(two), "from two") != null);
    try testing.expect(std.mem.indexOf(u8, try pz.updates(one), "from two") == null);
    try pz.finish();
    try testing.expect(std.mem.indexOf(u8, pz.server.request(1), "otter") != null);
    try testing.expect(std.mem.indexOf(u8, pz.server.request(1), "heron") == null);
}

test "PZZ-28 run: a prompt larger than a pipe, in pieces and with CRLF, arrives whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .replies = &.{.{ .text = "read" }}, .args = &.{"--no-tools"} });
    defer pz.deinit();
    const sid = try pz.newSession(1, "one");
    const big = try arena.alloc(u8, 300 * 1024);
    @memset(big, 'x');
    const line = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"first-word {s} last-wörd\"}}]}}}}\r\n", .{ sid, big });
    // The cuts fall inside the first bytes, inside the long text and inside the last letter.
    var from: usize = 0;
    for ([_]usize{ 5, 70_001, std.mem.indexOf(u8, line, "ö").? + 1, line.len - 1, line.len }) |to| {
        try iog.fileWriteAll(pz.child.stdin.?, line[from..to]);
        try iog.sleepNs(20 * std.time.ns_per_ms);
        from = to;
    }
    try pz.expectStop(2, "end_turn");
    try pz.finish();
    const sent = pz.server.request(0);
    try testing.expect(std.mem.indexOf(u8, sent, "first-word xxxx") != null);
    // The stub keeps the first 32 KiB. The length of the body says the rest came too.
    try testing.expect(try std.fmt.parseInt(usize, http_mock.header(sent, "content-length").?, 10) > big.len);
    try testing.expect(std.mem.indexOf(u8, pz.log.items, "\"text\":\"read\"") != null);
}

test "PZZ-28 run: the answer names why the model stopped, or what went wrong" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .raw = &.{
        try (Reply{ .text = "cut", .stop = "max_tokens" }).response(arena),
        .{ .status = "400 Bad Request", .headers = &.{ "Content-Type: application/json", "Connection: close" }, .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"the herons are out\"}}" },
        try (Reply{ .call = .{ .name = "ls", .args = "{}" } }).response(arena),
    }, .args = &.{ "--max-turns", "1" } });
    defer pz.deinit();
    const sid = try pz.newSession(1, "one");
    try pz.prompt(2, sid, "long");
    try pz.expectStop(2, "max_tokens");
    try pz.prompt(3, sid, "broken");
    try pz.expectError(3, -32603, "the herons are out");
    try pz.prompt(4, sid, "list");
    try pz.expectStop(4, "max_turn_requests");
    // A refused prompt costs no request and leaves the session as it is.
    try pz.request(5, "session/prompt", .{ .sessionId = sid, .prompt = [_]u8{} });
    try pz.expectError(5, -32602, "");
    try pz.prompt(6, sid, "/login");
    try pz.expectError(6, -32602, "works only in pz's own terminal");
    try pz.finish();
    try testing.expectEqual(@as(usize, 3), pz.server.requestCount());
}

test "PZZ-28 run: a picture reaches the model, and a broken one is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const Block = struct { type: []const u8 = "image", mimeType: []const u8 = "image/png", data: []const u8 };
    var pz: Client = undefined;
    try pz.start(arena, .{ .replies = &.{.{ .text = "a dot" }}, .args = &.{"--no-tools"} });
    defer pz.deinit();
    try testing.expect(std.mem.indexOf(u8, pz.log.items, "\"image\":true") != null);
    const sid = try pz.newSession(1, "one");
    try pz.request(2, "session/prompt", .{ .sessionId = sid, .prompt = [_]Block{.{ .data = "bm8=" }} });
    try pz.expectError(2, -32602, "A picture needs a mimeType");
    try pz.request(3, "session/prompt", .{ .sessionId = sid, .prompt = [_]Block{.{ .data = png }} });
    try pz.expectStop(3, "end_turn");
    try pz.finish();
    try testing.expect(std.mem.indexOf(u8, pz.server.request(0), png) != null);
}

test "PZZ-28 run: MCP servers of the client are named and not started, and their secrets stay out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |notices| {
        var pz: Client = undefined;
        try pz.start(arena, .{ .notices = notices });
        defer pz.deinit();
        const Env = struct { name: []const u8 = "KEY", value: []const u8 = "hunter2" };
        const Mcp = struct { name: []const u8, command: []const u8 = "/bin/false", args: []const []const u8 = &.{}, env: []const Env = &.{.{}} };
        try pz.request(1, "session/new", .{ .cwd = try pz.path("one"), .mcpServers = [_]Mcp{ .{ .name = "tickets" }, .{ .name = "maps" } } });
        const sid = try pz.sessionId(1);
        if (notices) _ = try pz.until("{\"sessionUpdate\":\"notice\",\"severity\":\"warning\",\"title\":\"MCP servers not started\",\"description\":\"pz does not start the client's MCP servers yet: tickets, maps.");
        try pz.finish();
        if (!notices) try testing.expectEqualStrings("", try pz.updates(sid));
        const said = try pz.stderr();
        try testing.expect(std.mem.indexOf(u8, said, "pz does not start the client's MCP servers yet: tickets, maps") != null);
        try testing.expect(std.mem.indexOf(u8, said, "hunter2") == null and std.mem.indexOf(u8, pz.log.items, "hunter2") == null);
    }
}

test "PZZ-28 run: a session that cannot start says why, and the connection stays" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .args = &.{ "--model", "no-such-model" } });
    defer pz.deinit();
    for ([_]u32{ 1, 2 }) |id| {
        try pz.request(id, "session/new", .{ .cwd = try pz.path("one"), .mcpServers = [_][]const u8{} });
        try pz.expectError(id, -32603, "no-such-model");
    }
    // Settings are the session's own: this folder has some that do not parse.
    try pz.tmp.dir.writeFile(iog.get(), .{ .sub_path = "one/.pz/settings.json", .data = "{" });
    try pz.request(3, "session/new", .{ .cwd = try pz.path("one"), .mcpServers = [_][]const u8{} });
    try pz.expectError(3, -32603, "");
    try pz.finish();
}

test "PZZ-28 run: native pz is an agent too, without pictures" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Client = undefined;
    try pz.start(arena, .{ .native = true, .replies = &.{
        .{ .call = .{ .name = "read", .args = "{\"path\":\"AGENTS.md\"}" } },
        .{ .text = "heron" },
    }, .args = &.{ "--native", "--provider", "anthropic", "--model", "claude-sonnet-4-5" } });
    defer pz.deinit();
    try testing.expect(std.mem.indexOf(u8, pz.log.items, "\"image\":false") != null);
    const sid = try pz.newSession(1, "one");
    try pz.prompt(2, sid, "the password?");
    try pz.expectStop(2, "end_turn");
    const said = try pz.updates(sid);
    try testing.expect(std.mem.indexOf(u8, said, "\"toolCallId\":\"t1\",\"status\":\"completed\"") != null);
    try testing.expect(std.mem.indexOf(u8, said, "The password of folder one is heron.") != null);
    try testing.expect(std.mem.indexOf(u8, said, "\"text\":\"heron\"") != null);
    try pz.finish();
}

test "PZZ-28 run: an option that cannot hold for a session stops pz before it speaks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { args: []const []const u8, code: []const u8 };
    for ([_]Case{
        .{ .args = &.{"do it"}, .code = "PromptInAcpMode" },
        .{ .args = &.{"@notes.md"}, .code = "PromptInAcpMode" },
        .{ .args = &.{"--continue"}, .code = "SessionFlagInAcpMode" },
        .{ .args = &.{ "--session-id", "mine" }, .code = "SessionFlagInAcpMode" },
        .{ .args = &.{ "--worktree", "w" }, .code = "SessionFlagInAcpMode" },
        .{ .args = &.{ "--session-dir", "sessions" }, .code = "RelativePathInAcpMode" },
        .{ .args = &.{ "--append-system-prompt", "." }, .code = "RelativePathInAcpMode" },
    }) |case| {
        var pz: Client = undefined;
        try pz.start(arena, .{ .args = case.args, .initialize = false });
        defer pz.deinit();
        const term = try pz.child.wait(iog.get());
        try testing.expect(term == .exited and term.exited != 0);
        try testing.expect(std.mem.indexOf(u8, try pz.stderr(), case.code) != null);
    }
    // A text is not a path.
    var pz: Client = undefined;
    try pz.start(arena, .{ .args = &.{ "--append-system-prompt", "Be brief." } });
    defer pz.deinit();
    try pz.finish();
}
