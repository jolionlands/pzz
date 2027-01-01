//! The questions of a permission mode, answered from the keyboard of a real
//! terminal: the real `pz` binary with `--permission-mode ask`, and a loopback
//! model that runs two commands at once.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const Step = H.InteractiveStep;

const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const ctrl_c = "\x03";

/// Picks an answer, which leaves the cursor on the first row. The last row, one
/// step up from there, submits.
fn pick(comptime digit: []const u8, comptime label: []const u8) [6]Step {
    return .{
        .{ .inject = digit },
        .{ .wait_for = .{ .text = "[x] " ++ label, .timeout_ms = 5000 } },
        .{ .snapshot = label },
        .{ .inject = "\x1b[A" },
        .{ .sleep = 200 },
        .{ .inject = enter },
    };
}

test "PZZ-22-PTY two commands at once are two questions, and each answer is for its own command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home/.pz", "profile", "work" }) |dir| try iog.makePath(tmp.dir, dir);
    try iog.writeFile(tmp.dir, "profile/settings.json", "{}");
    var calls: std.ArrayList(u8) = .empty;
    try calls.appendSlice(arena, "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[");
    for ([_][]const u8{ "first", "second" }, 0..) |name, at| {
        const args = try std.fmt.allocPrint(arena, "{{\"command\":\"echo hi > {s}.txt\"}}", .{name});
        try calls.print(arena, "{s}{{\"index\":{d},\"id\":\"call_{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{f}}}}}", .{ if (at == 0) "" else ",", at, at, std.json.fmt(args, .{}) });
    }
    try calls.appendSlice(arena, "]},\"finish_reason\":\"tool_calls\"}]}");
    var stub = kit.Stub{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .turns = &.{ calls.items, try kit.textTurn(arena, &.{"All through."}) },
    };
    defer stub.deinit();
    try iog.writeFile(tmp.dir, "profile/models.json", try std.fmt.allocPrint(arena, "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
        "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}", .{stub.port()}));
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&stub});
    defer stub.pokeJoin(thread);

    if (comptime is_win) {
        harness.conpty.screen_cols = 120;
        harness.conpty.screen_rows = 40;
    } else {
        harness.tui.initial_cols = 120;
        harness.tui.initial_rows = 40;
    }
    var env = try H.baseEnv(std.testing.allocator, try iog.realpathAlloc(arena, tmp.dir, "home"));
    defer env.deinit();
    const steps = [_]Step{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } },
        .{ .inject = "go" },
        .{ .sleep = 300 },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "The permission mode is \"ask\".", .timeout_ms = 30000 } },
        .{ .wait_for = .{ .text = "[ ] Deny", .timeout_ms = 5000 } },
    } ++ pick("1", "Approve") ++ [_]Step{
        // The first question is off the screen before the second one is on it.
        .{ .sleep = 1000 },
    } ++ pick("2", "Deny") ++ [_]Step{
        .{ .wait_for = .{ .text = "All through.", .timeout_ms = 30000 } },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    var out = try H.runPtyInteractive(std.testing.allocator, try iog.realpathAlloc(arena, tmp.dir, "work"), &env, &.{
        "--pi-profile", try iog.realpathAlloc(arena, tmp.dir, "profile"), "--offline", "--provider", "acme", "--model", "m", "--no-session", "--permission-mode", "ask",
    }, &steps);
    defer out.deinit(std.testing.allocator);
    // Which of the two asks first is up to their threads.
    const first = std.mem.indexOf(u8, out.snapshots[0].grid, "Run bash `echo hi > first.txt`?") != null;
    const names = if (first) [_][]const u8{ "first", "second" } else [_][]const u8{ "second", "first" };
    for (names, 0..) |name, at| {
        errdefer std.debug.print("{s}\n", .{out.snapshots[at].grid});
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[at].grid, try std.fmt.allocPrint(arena, "Run bash `echo hi > {s}.txt`?", .{name})) != null);
        const made = if (tmp.dir.access(iog.get(), try std.fmt.allocPrint(arena, "work/{s}.txt", .{name}), .{})) |_| true else |_| false;
        try std.testing.expectEqual(at == 0, made);
    }
}
