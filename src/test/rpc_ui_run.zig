//! RPC-UI over real pipes: a client drives `pz --mode rpc` and answers what the
//! run asks.
//!
//! The tests run the built `pz` with a HOME and a Pi agent directory of their
//! own. The model is a stub on the loopback interface that calls the `ask` tool
//! and then answers. Nothing leaves the machine.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");

/// One Anthropic answer: a call of `ask` with one question, or plain text.
fn askSse(arena: std.mem.Allocator) ![]const u8 {
    const args = "{\"questions\":[{\"id\":\"color\",\"question\":\"Which color?\",\"options\":[{\"label\":\"red\"},{\"label\":\"blue\"}],\"allow_other\":false}]}";
    return std.fmt.allocPrint(arena, "event: message_start\n" ++
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":3,\"output_tokens\":1}}}}}}\n\n" ++
        "event: content_block_start\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"ask\"}}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n" ++
        "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "event: message_delta\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n", .{std.json.fmt(args, .{})});
}

const text_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"asked and answered\"}}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn sse(body: []const u8) http_mock.Response {
    return .{ .headers = &.{ "Content-Type: text/event-stream", "Connection: close" }, .body = body };
}

/// A running `pz --mode rpc` and the client's end of its pipes.
const Session = struct {
    arena: std.mem.Allocator,
    tmp: testing.TmpDir,
    server: http_mock.Server,
    thread: std.Thread,
    child: std.process.Child,
    reader: std.Io.File.Reader,
    /// Every record read so far.
    log: std.ArrayList(u8) = .empty,
    finished: bool = false,

    /// `answers` are the model's, one per request. A question waits
    /// `timeout_ms` at most, so a session that is never answered ends too.
    fn start(self: *Session, arena: std.mem.Allocator, answers: []const http_mock.Response, timeout_ms: u32) !void {
        self.arena = arena;
        self.log = .empty;
        self.finished = false;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const dir = self.tmp.dir;
        for ([_][]const u8{ "home/.pi/agent", "home/.pz", "cwd" }) |path| try iog.makePath(dir, path);
        const home = try iog.realpathAlloc(arena, dir, "home");
        const cwd = try iog.realpathAlloc(arena, dir, "cwd");
        self.server = try http_mock.Server.initSeqOwned(testing.allocator, answers);
        errdefer self.server.deinit();
        const url = try self.server.urlAlloc(arena, "");
        try iog.writeFile(dir, "home/.pz/settings.json", try std.fmt.allocPrint(arena, "{{\"rpcUiTimeoutMs\":{d}}}", .{timeout_ms}));
        try iog.writeFile(dir, "home/.pi/agent/settings.json", "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
        try iog.writeFile(dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        try iog.writeFile(dir, "home/.pi/agent/models.json", try std.fmt.allocPrint(arena, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url}));

        var env = try iog.environMap(arena);
        try env.put("HOME", home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        if (builtin.os.tag == .windows) {
            for ([_][]const u8{ "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP" }) |name| try env.put(name, home);
        }
        // The developer's own profile must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        self.child = try std.process.spawn(iog.get(), .{
            .argv = &.{ try iog.realpathAlloc(arena, iog.cwd(), build_options.pz_bin_path), "--mode", "rpc", "--no-session" },
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.reader = self.child.stdout.?.reader(iog.get(), try arena.alloc(u8, 256 * 1024));
        self.thread = try self.server.spawn();
    }

    fn send(self: *Session, line: []const u8) !void {
        try iog.fileWriteAll(self.child.stdin.?, line);
        try iog.fileWriteAll(self.child.stdin.?, "\n");
    }

    fn respond(self: *Session, id: []const u8, answer: []const u8) !void {
        try self.send(try std.fmt.allocPrint(self.arena, "{{\"type\":\"extension_ui_response\",\"id\":\"{s}\",{s}}}", .{ id, answer }));
    }

    /// The next record whose text holds `needle`. A turn that ends without it
    /// is a failure: nothing more comes then.
    fn until(self: *Session, needle: []const u8) ![]const u8 {
        errdefer std.debug.print("RPC-UI: no record with {s} came; the records:\n{s}\n", .{ needle, self.log.items });
        while (true) {
            const line = try self.reader.interface.takeDelimiterExclusive('\n');
            self.reader.interface.toss(1);
            try self.log.print(self.arena, "{s}\n", .{line});
            if (std.mem.indexOf(u8, line, needle) != null) return self.arena.dupe(u8, line);
            if (std.mem.startsWith(u8, line, "{\"type\":\"agent_settled\"")) return error.TurnEnded;
        }
    }

    /// The question of the running turn: its id, and its record without it.
    fn question(self: *Session) !struct { id: []const u8, text: []const u8 } {
        const line = try self.until("\"extension_ui_request\"");
        const record = (try std.json.parseFromSliceLeaky(std.json.Value, self.arena, line, .{})).object;
        const id = record.get("id").?.string;
        return .{ .id = id, .text = try std.mem.replaceOwned(u8, self.arena, line, id, "ID") };
    }

    /// Closes stdin and waits for the end. The model's requests stay readable.
    fn finish(self: *Session) !void {
        self.child.stdin.?.close(iog.get());
        self.child.stdin = null;
        _ = self.reader.interface.discardRemaining() catch {};
        const term = try self.child.wait(iog.get());
        self.finished = true;
        try self.server.join(self.thread);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    }

    fn deinit(self: *Session) void {
        if (!self.finished) {
            self.child.kill(iog.get());
            self.server.join(self.thread) catch {};
        }
        self.server.deinit();
        self.tmp.cleanup();
    }
};

const red_or_blue = "{\"type\":\"extension_ui_request\",\"id\":\"ID\",\"method\":\"select\",\"title\":\"Which color?\",\"options\":[\"red\",\"blue\"],\"timeout\":20000}";
/// What the model reads instead of an answer.
const cancelled = "\"content\":\"cancelled:user\"";
const go = "{\"type\":\"prompt\",\"id\":\"go\",\"message\":\"paint it\"}";

test "RPC-UI-RUN the client answers the ask tool and the turn goes on with it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pz: Session = undefined;
    try pz.start(arena, &.{ sse(try askSse(arena)), sse(text_sse) }, 20_000);
    defer pz.deinit();

    // Nobody waits for this one yet.
    try pz.respond("early", "\"value\":\"red\"");
    try testing.expectEqualStrings("{\"id\":\"early\",\"type\":\"response\",\"command\":\"extension_ui_response\",\"success\":false," ++
        "\"error\":\"No question with this id is waiting. It was answered, cancelled or timed out, or it was never asked.\"}", try pz.until("\"early\""));
    try pz.send(go);
    const asked = try pz.question();
    try testing.expectEqualStrings(red_or_blue, asked.text);
    // Other requests are served while the question is open.
    try pz.send("{\"type\":\"get_state\",\"id\":\"state\"}");
    try testing.expect(std.mem.indexOf(u8, try pz.until("\"state\""), "\"isStreaming\":true") != null);
    // An answer that was not offered does not end the question.
    try pz.respond(asked.id, "\"value\":\"green\"");
    try testing.expect(std.mem.indexOf(u8, try pz.until("\"extension_ui_response\""), "\"error\":\"Expected value to be one of the options.\"") != null);
    try pz.respond(asked.id, "\"value\":\"blue\"");
    _ = try pz.until("\"text\":\"asked and answered\"");
    _ = try pz.until("{\"type\":\"agent_settled\",\"aborted\":false}");
    // Too late: the question is over.
    try pz.respond(asked.id, "\"value\":\"red\"");
    try testing.expect(std.mem.indexOf(u8, try pz.until("\"extension_ui_response\""), "No question with this id is waiting.") != null);
    try pz.finish();

    try testing.expectEqual(@as(usize, 2), pz.server.requestCount());
    // The tool is offered to the model, and its result is the answer.
    try testing.expect(std.mem.indexOf(u8, pz.server.request(0), "\"name\":\"ask\"") != null);
    try testing.expect(std.mem.indexOf(u8, pz.server.request(1), "{\\\"cancelled\\\":false,\\\"answers\\\":[{\\\"id\\\":\\\"color\\\",\\\"answer\\\":\\\"blue\\\",\\\"index\\\":1}]}") != null);
}

test "RPC-UI-RUN a question that is cancelled or never answered lets the turn go on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |cancel| {
        var pz: Session = undefined;
        try pz.start(arena, &.{ sse(try askSse(arena)), sse(text_sse) }, if (cancel) 20_000 else 300);
        defer pz.deinit();
        try pz.send(go);
        const asked = try pz.question();
        if (cancel) try pz.respond(asked.id, "\"cancelled\":true");
        _ = try pz.until("\"text\":\"asked and answered\"");
        _ = try pz.until("{\"type\":\"agent_settled\",\"aborted\":false}");
        try pz.finish();
        try testing.expectEqual(@as(usize, 2), pz.server.requestCount());
        try testing.expect(std.mem.indexOf(u8, pz.server.request(1), cancelled) != null);
    }
}

test "RPC-UI-RUN abort ends the turn that waits for an answer, and a closed stdin ends the run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        var pz: Session = undefined;
        try pz.start(arena, &.{ sse(try askSse(arena)), sse(text_sse) }, 20_000);
        defer pz.deinit();
        try pz.send(go);
        const asked = try pz.question();
        try pz.send("{\"type\":\"abort\",\"id\":\"stop\"}");
        _ = try pz.until("{\"type\":\"agent_settled\",\"aborted\":true}");
        try testing.expectEqualStrings("{\"id\":\"stop\",\"type\":\"response\",\"command\":\"abort\",\"success\":true}", try pz.until("\"stop\""));
        try pz.respond(asked.id, "\"value\":\"red\"");
        try testing.expect(std.mem.indexOf(u8, try pz.until("\"extension_ui_response\""), "\"success\":false") != null);
        try pz.finish();
        // The aborted turn asked the model nothing more.
        try testing.expectEqual(@as(usize, 1), pz.server.requestCount());
    }
    {
        var pz: Session = undefined;
        try pz.start(arena, &.{ sse(try askSse(arena)), sse(text_sse) }, 0);
        defer pz.deinit();
        try pz.send(go);
        const asked = try pz.question();
        // Without a limit the request has no `timeout`.
        try testing.expect(std.mem.indexOf(u8, asked.text, "timeout") == null);
        try pz.finish();
        try testing.expect(std.mem.indexOf(u8, pz.server.request(1), cancelled) != null);
    }
}
