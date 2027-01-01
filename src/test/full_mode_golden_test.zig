//! A run that names no permission mode prints what pz printed before there were
//! modes: the bytes of print and JSON mode, through the real binary and a model
//! on the loopback interface.
//!
//! `fixtures/full_mode_*.txt` is what this file wrote at the commit before the
//! modes (b5cf21a). It uses nothing of the modes, so it runs there unchanged;
//! that is how to check the fixtures, and how to write them again.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");

/// Three calls at once: a file in the folder, one beside it, and a command. The
/// next answer reads a file that is not there, and the last one is text.
const calls = [_][2][]const u8{
    .{ "write", "{\"path\":\"in.txt\",\"content\":\"x\\n\"}" },
    .{ "write", "{\"path\":\"../other/up.txt\",\"content\":\"x\\n\"}" },
    .{ "bash", "{\"command\":\"echo hi > shell.txt; cat shell.txt\"}" },
};

fn callsSse(arena: std.mem.Allocator, tools: []const [2][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, start_sse);
    for (tools, 0..) |tool, at| try out.print(arena, "event: content_block_start\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}{d}\",\"name\":\"{s}\"}}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n" ++
        "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{ at, tool[0], at, tool[0], at, std.json.fmt(tool[1], .{}), at });
    try out.appendSlice(arena, endSse("tool_use"));
    return out.items;
}

const start_sse = "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n";
const text_sse = start_sse ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"all through\"}}\n\n" ++ endSse("end_turn");

fn endSse(comptime reason: []const u8) []const u8 {
    return "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ reason ++ "\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
}

fn sse(body: []const u8) http_mock.Response {
    return .{ .headers = &.{ "Content-Type: text/event-stream", "Connection: close" }, .body = body };
}

/// Puts a word in place of what differs from run to run: the test's folder, ids
/// of the session, and times.
fn steady(arena: std.mem.Allocator, text: []const u8, folder: []const u8) ![]const u8 {
    const in = try std.mem.replaceOwned(u8, arena, text, folder, "<DIR>");
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    scan: while (i < in.len) {
        for ([_]struct { []const u8, []const u8 }{
            .{ "hhhhhhhh-hhhh-hhhh-hhhh-hhhhhhhhhhhh", "<ID>" },
            .{ "dddd-dd-ddTdd:dd:dd.dddZ", "<TIME>" },
            .{ "dddd-dd-ddTdd-dd-dd-dddZ", "<TIME>" },
        }) |shape| if (fits(in[i..], shape[0])) {
            try out.appendSlice(arena, shape[1]);
            i += shape[0].len;
            continue :scan;
        };
        // A tool that took no whole millisecond has no duration at all.
        for ([_]struct { []const u8, []const u8 }{ .{ "\"timestamp\":", "\"timestamp\":0" }, .{ ",\"durationMs\":", "" } }) |key| {
            if (!std.mem.startsWith(u8, in[i..], key[0])) continue;
            const digits = i + key[0].len;
            var end = digits;
            while (end < in.len and std.ascii.isDigit(in[end])) end += 1;
            if (end == digits) continue;
            try out.appendSlice(arena, key[1]);
            i = end;
            continue :scan;
        }
        try out.append(arena, in[i]);
        i += 1;
    }
    return out.items;
}

fn fits(text: []const u8, shape: []const u8) bool {
    if (text.len < shape.len) return false;
    for (text[0..shape.len], shape) |c, want| if (!switch (want) {
        'h' => std.ascii.isHex(c),
        'd' => std.ascii.isDigit(c),
        else => c == want,
    }) return false;
    return true;
}

fn play(arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home/.pi/agent", "home/.pz", "repo/.git", "repo/sub", "repo/other" }) |path| try iog.makePath(tmp.dir, path);
    var server = try http_mock.Server.initSeqOwned(testing.allocator, &.{
        sse(try callsSse(arena, calls[0..1])),
        sse(try callsSse(arena, calls[1..2])),
        sse(try callsSse(arena, calls[2..])),
        sse(try callsSse(arena, &.{.{ "read", "{\"path\":\"missing.txt\"}" }})),
        sse(text_sse),
    });
    defer server.deinit();
    try iog.writeFile(tmp.dir, "home/.pi/agent/settings.json", "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try iog.writeFile(tmp.dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
    try iog.writeFile(tmp.dir, "home/.pi/agent/models.json", try std.fmt.allocPrint(arena, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{try server.urlAlloc(arena, "")}));
    var env = try iog.environMap(arena);
    try env.put("HOME", try iog.realpathAlloc(arena, tmp.dir, "home"));
    try env.put("PZ_SKIP_VERSION_CHECK", "1");
    for ([_][]const u8{ "PI_CODING_AGENT_DIR", "PZ_NATIVE" }) |key| _ = env.swapRemove(key);
    const full = try std.mem.concat(arena, []const u8, &.{ &.{try iog.realpathAlloc(arena, iog.cwd(), build_options.pz_bin_path)}, argv });
    const thread = try server.spawn();
    const err_file = try tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
    var child = child: {
        defer err_file.close(iog.get());
        break :child try std.process.spawn(iog.get(), .{ .argv = full, .cwd = .{ .path = try iog.realpathAlloc(arena, tmp.dir, "repo/sub") }, .environ_map = &env, .stdin = .ignore, .stdout = .pipe, .stderr = .{ .file = err_file } });
    };
    var reader = child.stdout.?.reader(iog.get(), &.{});
    const stdout = try reader.interface.allocRemaining(arena, .limited(4 * 1024 * 1024));
    const term = try child.wait(iog.get());
    try server.join(thread);
    const stderr = try tmp.dir.readFileAlloc(iog.get(), "stderr.txt", arena, .limited(256 * 1024));
    const text = try std.fmt.allocPrint(arena, "{s}--- stderr\n{s}--- exit {d}\n", .{ stdout, stderr, term.exited });
    return steady(arena, text, try iog.realpathAlloc(arena, tmp.dir, "."));
}

test "PZZ-23-GOLDEN without a permission mode print and JSON mode write the bytes they always wrote" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the shell line, and the paths
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "-p", "go", "--no-session" }, @embedFile("fixtures/full_mode_print.txt") },
        .{ &.{ "--mode", "json", "--prompt", "go", "--no-session" }, @embedFile("fixtures/full_mode_json.txt") },
    }) |case| {
        const got = try play(arena, case[0]);
        try testing.expectEqualStrings(case[1], got);
    }
}
