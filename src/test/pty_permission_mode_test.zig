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

/// One run of `pz` on a terminal of its own, over a model that says `turns`.
fn play(arena: std.mem.Allocator, tmp: *std.testing.TmpDir, turns: []const []const u8, mode_args: []const []const u8, steps: []const Step) !H.InteractiveOut {
    for ([_][]const u8{ "home/.pz", "profile", "work" }) |dir| try iog.makePath(tmp.dir, dir);
    try iog.writeFile(tmp.dir, "profile/settings.json", "{}");
    var stub = kit.Stub{ .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }), .turns = turns };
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
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{
        "--pi-profile", try iog.realpathAlloc(arena, tmp.dir, "profile"), "--offline", "--provider", "acme", "--model", "m", "--no-session",
    }, mode_args });
    return H.runPtyInteractive(std.testing.allocator, try iog.realpathAlloc(arena, tmp.dir, "work"), &env, argv, steps);
}

fn isThere(tmp: *std.testing.TmpDir, path: []const u8) bool {
    return if (tmp.dir.access(iog.get(), path, .{})) |_| true else |_| false;
}

/// The mode the footer names: the last place the screen has it. The status line
/// of the key is above it.
fn footerMode(grid: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOf(u8, grid, "mode: ") orelse return null;
    const rest = grid[at + "mode: ".len ..];
    return rest[0 .. std.mem.indexOf(u8, rest, "  ") orelse rest.len];
}

test "PZZ-23-PTY the three modes at the terminal: what is asked, what runs, what the footer says" {
    const Case = struct { args: []const []const u8, footer: ?[]const u8, questions: usize, in: bool, rest: bool };
    for ([_]Case{
        .{ .args = &.{}, .footer = null, .questions = 0, .in = true, .rest = true },
        .{ .args = &.{ "--permission-mode", "full" }, .footer = null, .questions = 0, .in = true, .rest = true },
        .{ .args = &.{ "--permission-mode", "accept-edits" }, .footer = "accept edits", .questions = 2, .in = true, .rest = false },
        .{ .args = &.{ "--permission-mode", "ask" }, .footer = "ask", .questions = 3, .in = false, .rest = false },
    }) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        // One after the other, so the questions come in this order.
        const turns = [_][]const u8{
            try kit.toolCallLine(arena, "write", "{\"path\":\"in.txt\",\"content\":\"x\"}", "call_1"),
            try kit.toolCallLine(arena, "write", "{\"path\":\"../up.txt\",\"content\":\"x\"}", "call_2"),
            try kit.toolCallLine(arena, "bash", "{\"command\":\"echo hi > shell.txt\"}", "call_3"),
            try kit.textTurn(arena, &.{"All through."}),
        };
        var steps: std.ArrayList(Step) = .empty;
        try steps.appendSlice(arena, &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } },
            .{ .inject = "go" },
            .{ .sleep = 300 },
            .{ .snapshot = "footer" },
            .{ .inject = enter },
        });
        const asked = [_][]const u8{ "in.txt?", "up.txt?", "shell.txt`?" };
        for (asked[asked.len - case.questions ..]) |what| {
            try steps.append(arena, .{ .wait_for = .{ .text = what, .timeout_ms = 30000 } });
            try steps.append(arena, .{ .wait_for = .{ .text = "[ ] Deny", .timeout_ms = 5000 } });
            try steps.appendSlice(arena, &pick("2", "Deny"));
        }
        try steps.appendSlice(arena, &.{
            .{ .wait_for = .{ .text = "All through.", .timeout_ms = 30000 } },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 900 },
        });
        var out = try play(arena, &tmp, &turns, case.args, steps.items);
        defer out.deinit(std.testing.allocator);
        errdefer std.debug.print("{any}\n{s}\n", .{ case.footer, out.snapshots[0].grid });
        if (case.footer) |want| try std.testing.expectEqualStrings(want, footerMode(out.snapshots[0].grid) orelse "") else try std.testing.expect(footerMode(out.snapshots[0].grid) == null);
        try std.testing.expectEqual(1 + case.questions, out.snapshots.len);
        try std.testing.expectEqual(case.in, isThere(&tmp, "work/in.txt"));
        try std.testing.expectEqual(case.rest, isThere(&tmp, "up.txt"));
        try std.testing.expectEqual(case.rest, isThere(&tmp, "work/shell.txt"));
    }
}

test "PZZ-23-PTY Alt+A lowers the mode of a turn that runs, from its next tool call on" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const turns = [_][]const u8{
        try kit.toolCallLine(arena, "bash", "{\"command\":\"echo hi > begun.txt; sleep 4; echo hi > first.txt\"}", "call_1"),
        try kit.toolCallLine(arena, "bash", "{\"command\":\"echo hi > second.txt\"}", "call_2"),
        try kit.textTurn(arena, &.{"All through."}),
    };
    const steps = [_]Step{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } },
        .{ .inject = "go" },
        .{ .sleep = 300 },
        .{ .snapshot = "before" },
        .{ .inject = enter },
        // The first command is at work when the key comes.
        .{ .wait_for = .{ .text = "begun.txt", .timeout_ms = 30000 } },
        .{ .inject = "\x1ba" },
        .{ .wait_for = .{ .text = "Permission mode: ask, from the next tool call on.", .timeout_ms = 3000 } },
        .{ .snapshot = "lowered" },
        .{ .wait_for = .{ .text = "Run bash `echo hi > second.txt`?", .timeout_ms = 30000 } },
        .{ .wait_for = .{ .text = "[ ] Deny", .timeout_ms = 5000 } },
    } ++ pick("2", "Deny") ++ [_]Step{
        .{ .wait_for = .{ .text = "All through.", .timeout_ms = 30000 } },
        .{ .sleep = 500 },
        .{ .inject = "\x1ba" },
        .{ .wait_for = .{ .text = "Permission mode: accept edits", .timeout_ms = 5000 } },
        .{ .snapshot = "accept" },
        .{ .inject = "\x1ba" },
        .{ .wait_for = .{ .text = "Permission mode: full", .timeout_ms = 5000 } },
        .{ .snapshot = "full" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    var out = try play(arena, &tmp, &turns, &.{}, &steps);
    defer out.deinit(std.testing.allocator);
    const want = [_]?[]const u8{ null, "ask", null, "accept edits", "full" };
    try std.testing.expectEqual(want.len, out.snapshots.len);
    for (want, out.snapshots, 0..) |mode, snapshot, at| {
        if (at == 2) continue; // the question is on the screen
        errdefer std.debug.print("{d}:\n{s}\n", .{ at, snapshot.grid });
        if (mode) |text| try std.testing.expectEqualStrings(text, footerMode(snapshot.grid) orelse "") else try std.testing.expect(footerMode(snapshot.grid) == null);
    }
    // The command that ran already is not stopped. The next one was asked about.
    try std.testing.expect(isThere(&tmp, "work/first.txt"));
    try std.testing.expect(!isThere(&tmp, "work/second.txt"));
}
