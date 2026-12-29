//! JSON-STDIN: a program that sends its prompt on stdin gets one turn.
//!
//! The tests run the built `pz` over real pipes, in json mode, with a HOME and
//! a Pi agent directory of their own. The model is a stub on the loopback
//! interface that answers in Anthropic's SSE. Nothing leaves the machine.
//!
//! Pi v1.4.0 reads a piped stdin to its end and sends it as one message
//! (`main.js:49-68`, `:725-735`, `cli/initial-message.js`).
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");

const answer =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"read it all\"}}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const response = http_mock.Response{
    .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
    .body = answer,
};

/// What a run left behind: its exit code, its streams and the number of
/// requests the model stub served.
const Result = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
    requests: usize,

    /// The text of every user message of the event stream, in order.
    fn userTexts(self: Result, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, self.stdout, '\n');
        while (lines.next()) |line| {
            const record = (try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{})).object;
            if (!std.mem.eql(u8, record.get("type").?.string, "message_end")) continue;
            const message = record.get("message").?.object;
            if (!std.mem.eql(u8, message.get("role").?.string, "user")) continue;
            try out.append(arena, message.get("content").?.string);
        }
        return out.items;
    }
};

/// Runs `pz argv` with `input` on a pipe that is closed after it. The stub
/// serves up to eight turns, so a prompt that is split into several shows as a
/// count and not as a model that never answers.
fn run(arena: std.mem.Allocator, argv: []const []const u8, input: []const u8) !Result {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pi/agent");
    try iog.makePath(tmp.dir, "cwd");
    const home = try iog.realpathAlloc(arena, tmp.dir, "home");
    const cwd = try iog.realpathAlloc(arena, tmp.dir, "cwd");
    const exe = try iog.realpathAlloc(arena, iog.cwd(), build_options.pz_bin_path);

    var server = try http_mock.Server.initSeqOwned(testing.allocator, &@as([8]http_mock.Response, @splat(response)));
    defer server.deinit();
    const url = try server.urlAlloc(arena, "");
    try iog.writeFile(tmp.dir, "home/.pi/agent/settings.json", "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try iog.writeFile(tmp.dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
    try iog.writeFile(tmp.dir, "home/.pi/agent/models.json", try std.fmt.allocPrint(arena, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url}));

    var env = try iog.environMap(arena);
    try env.put("HOME", home);
    try env.put("PZ_SKIP_VERSION_CHECK", "1");
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP" }) |name| try env.put(name, home);
    }
    // The developer's own profile must not reach the child.
    _ = env.swapRemove("PI_CODING_AGENT_DIR");
    _ = env.swapRemove("PZ_NATIVE");

    const out_file = try tmp.dir.createFile(iog.get(), "stdout.txt", .{});
    const err_file = try tmp.dir.createFile(iog.get(), "stderr.txt", .{});
    const thread = try server.spawn();
    const code = exit: {
        defer out_file.close(iog.get());
        defer err_file.close(iog.get());
        var child = std.process.spawn(iog.get(), .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{exe}, argv }),
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        }) catch |err| break :exit err;
        const written = iog.fileWriteAll(child.stdin.?, input);
        child.stdin.?.close(iog.get());
        child.stdin = null;
        const term = child.wait(iog.get()) catch |err| break :exit err;
        written catch |err| break :exit err;
        break :exit switch (term) {
            .exited => |status| status,
            else => error.TestUnexpectedResult,
        };
    };
    try server.join(thread);
    return .{
        .code = try code,
        .stdout = try tmp.dir.readFileAlloc(iog.get(), "stdout.txt", arena, .limited(2 * 1024 * 1024)),
        .stderr = try tmp.dir.readFileAlloc(iog.get(), "stderr.txt", arena, .limited(64 * 1024)),
        .requests = server.requestCount(),
    };
}

/// One turn, whose user message is exactly `want`.
fn expectOneTurn(arena: std.mem.Allocator, result: Result, want: []const u8) !void {
    errdefer std.debug.print("JSON-STDIN: exit {d}, {d} request(s)\nstdout: {s}\nstderr: {s}\n", .{ result.code, result.requests, result.stdout, result.stderr });
    try testing.expectEqual(@as(u8, 0), result.code);
    const texts = try result.userTexts(arena);
    try testing.expectEqual(@as(usize, 1), texts.len);
    try testing.expectEqualStrings(want, texts[0]);
    try testing.expectEqual(@as(usize, 1), result.requests);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "\"text\":\"read it all\"") != null);
}

test "JSON-STDIN-RUN a prompt of several lines on stdin is one turn of a json run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prompt = "Fix the parser.\n\n- keep the tests\n- say what changed";

    try expectOneTurn(arena, try run(arena, &.{ "--mode", "json", "-p", "--no-session" }, prompt ++ "\n"), prompt);
    // Pi takes the pipe as one message without `-p` too.
    try expectOneTurn(arena, try run(arena, &.{ "--mode", "json", "--no-session" }, prompt ++ "\n"), prompt);
}

test "JSON-STDIN-RUN -p alone answers the prompt on stdin" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), &.{ "-p", "--no-session" }, "one\ntwo\n");
    errdefer std.debug.print("JSON-STDIN: exit {d}\nstdout: {s}\nstderr: {s}\n", .{ result.code, result.stdout, result.stderr });
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("read it all\n", result.stdout);
    try testing.expectEqual(@as(usize, 1), result.requests);
}

test "JSON-STDIN-RUN a prompt longer than one line's limit is one turn of a json run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The line reader stopped at 64 KiB.
    const long: [100 * 1024]u8 = @splat('x');
    const prompt = long ++ "\nand the last line";
    const result = try run(arena, &.{ "--mode", "json", "-p", "--no-session" }, prompt);
    try testing.expectEqual(@as(u8, 0), result.code);
    const texts = try result.userTexts(arena);
    try testing.expectEqual(@as(usize, 1), texts.len);
    try testing.expectEqualStrings(prompt, texts[0]);
}

test "JSON-STDIN-RUN an empty pipe prompts nothing and writes the session header" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try run(arena, &.{ "--mode", "json", "-p", "--no-session" }, "\n \n");
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqual(@as(usize, 0), result.requests);
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    const header = (try std.json.parseFromSliceLeaky(std.json.Value, arena, lines.next().?, .{})).object;
    try testing.expectEqualStrings("session", header.get("type").?.string);
    try testing.expect(lines.next() == null);
}
