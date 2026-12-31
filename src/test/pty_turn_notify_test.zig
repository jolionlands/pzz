//! The person in another window is told that a turn ended or that pz asks.
//!
//! The real `pz` binary runs in a terminal that shows OSC 777 (`WT_SESSION`),
//! over a Pi profile and the loopback chat-completions stub of
//! `pty_win_kit.zig`. The bytes it writes to that terminal are the evidence.
//! ConPTY on Windows, forkpty on POSIX.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");
const stub_fixture = @import("stub_fixture.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const Step = H.InteractiveStep;

/// The startup needle (`pty_footer_cycle_test.zig`).
const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const ctrl_c = "\x03";
const front = "\x1b[I";
const away = "\x1b[O";

const done = "\x1b]777;notify;Desk;done\x1b\\";
const needs_you = "\x1b]777;notify;Desk;needs you\x1b\\";

const ask_args = "{\"questions\":[{\"id\":\"color\",\"question\":\"Which color?\",\"options\":[{\"label\":\"red\"},{\"label\":\"blue\"}],\"allow_other\":false}]}";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.mem.Allocator,
    env: std.process.Environ.Map,

    fn init(arena: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "home/.pz", "profile", "work", "bin", "sessions" }) |dir| try iog.makePath(tmp.dir, dir);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        if (comptime is_win) {
            harness.conpty.screen_cols = 120;
            harness.conpty.screen_rows = 40;
        } else {
            harness.tui.initial_cols = 120;
            harness.tui.initial_rows = 40;
        }
        var env = try H.baseEnv(std.testing.allocator, try iog.realpathAlloc(arena, tmp.dir, "home"));
        errdefer env.deinit();
        try env.put("WT_SESSION", "1");
        return .{ .tmp = tmp, .arena = arena, .env = env };
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, sub: []const u8) ![]const u8 {
        return iog.realpathAlloc(self.arena, self.tmp.dir, sub);
    }

    /// A program that writes down its arguments and then takes `sleep_ms`.
    fn command(self: *Fixture, sleep_ms: u64) ![]const u8 {
        const bin = try self.path("bin");
        const log = try std.fs.path.join(self.arena, &.{ bin, "said" });
        const exe = if (is_win) try iog.realpathAlloc(self.arena, iog.cwd(), build_options.stub_cli_path) else "";
        try stub_fixture.install(self.arena, self.tmp.dir, "bin", bin, "tell", exe, log, .{ .sleep_ms = sleep_ms, .log_format = .joined });
        return std.fs.path.join(self.arena, &.{ bin, try stub_fixture.stubFileName(self.arena, "tell") });
    }

    /// What the program was called with, one line per call.
    fn said(self: *Fixture) ![]const u8 {
        return self.tmp.dir.readFileAlloc(iog.get(), "bin/said", self.arena, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
    }

    /// Runs `pz` and returns the bytes the terminal got.
    fn run(self: *Fixture, settings: []const u8, turns: []const []const u8, args: []const []const u8, steps: []const Step) ![]const u8 {
        // Every line of an answer takes this long, so an answer of three lines
        // takes longer than the 300 ms the tests set as the limit.
        var stub = kit.Stub{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .turns = turns,
            .gap_ms = 200,
        };
        defer stub.deinit();
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/settings.json", .data = settings });
        const models = try std.fmt.allocPrint(self.arena, "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}", .{stub.port()});
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
        const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&stub});
        defer stub.pokeJoin(thread);

        const argv = try std.mem.concat(self.arena, []const u8, &.{
            &.{ "--pi-profile", try self.path("profile"), "--offline", "--provider", "acme", "--model", "m", "--session-dir", try self.path("sessions") },
            args,
        });
        var out = try H.runPtyInteractive(std.testing.allocator, try self.path("work"), &self.env, argv, steps);
        defer out.deinit(std.testing.allocator);
        // pz ended by itself and in time, whatever the command still does.
        const term = @as(?std.process.Child.Term, out.term) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
        for (out.snapshots) |snap| if (std.mem.indexOf(u8, snap.grid, "[I") != null or std.mem.indexOf(u8, snap.grid, "[O") != null) {
            std.debug.print("TURN-NOTIFY-PTY a focus report on the screen:\n{s}\n", .{snap.grid});
            return error.TestUnexpectedResult;
        };
        return self.arena.dupe(u8, if (comptime is_win) out.output else out.raw);
    }
};

fn prompt(arena: std.mem.Allocator, text: []const u8, answer: []const u8) ![]const Step {
    return arena.dupe(Step, &.{
        .{ .inject = text },
        .{ .sleep = 200 },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = answer, .timeout_ms = 30000 } },
        // The last line of the answer, the end of the turn and what follows it.
        .{ .sleep = 1200 },
    });
}

const quit = [_]Step{ .{ .snapshot = "end" }, .{ .inject = ctrl_c ++ ctrl_c }, .{ .sleep = 900 } };

fn expectCount(want: usize, bytes: []const u8, needle: []const u8) !void {
    const got = kit.count(bytes, needle);
    if (got == want) return;
    std.debug.print("TURN-NOTIFY-PTY {d} of {f}, expected {d}\n", .{ got, std.zig.fmtString(needle), want });
    return error.TestUnexpectedResult;
}

test "TURN-NOTIFY-PTY a long turn and a question are told once each, and nothing while the terminal is in front" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(arena);
    defer fx.deinit();

    // The command outlives pz: it must hold up neither a turn nor the exit.
    const settings = try std.fmt.allocPrint(arena, "{{\"notifyAfterMs\":300,\"notifyCommand\":[{f},\"-t\"]}}", .{std.json.fmt(try fx.command(20_000), .{})});
    const turns = [_][]const u8{
        try kit.textTurn(arena, &.{ "One", " is", " told." }),
        try kit.textTurn(arena, &.{ "Two", " is", " seen." }),
        try kit.toolCallTurn(arena, "ask", ask_args, "call_1"),
        try kit.textTurn(arena, &.{ "Red", " it", " is." }),
    };
    const steps = try std.mem.concat(arena, Step, &.{
        &.{.{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } }},
        try prompt(arena, "first secret", "One is told."),
        &.{.{ .inject = front }},
        try prompt(arena, "second secret", "Two is seen."),
        &.{ .{ .inject = "third secret" }, .{ .sleep = 200 }, .{ .inject = enter }, .{ .inject = away } },
        &.{ .{ .wait_for = .{ .text = "Which color?", .timeout_ms = 30000 } }, .{ .sleep = 500 }, .{ .snapshot = "question" } },
        // Its first answer, and the last row, one step up from the first.
        &.{ .{ .inject = "1" }, .{ .wait_for = .{ .text = "[x] red", .timeout_ms = 5000 } }, .{ .inject = "\x1b[A" }, .{ .sleep = 200 } },
        try prompt(arena, "", "Red it is."),
        &quit,
    });
    const bytes = try fx.run(settings, &turns, &.{ "--name", "Desk" }, steps);
    errdefer std.debug.print("TURN-NOTIFY-PTY the command was called with:\n{s}\n", .{fx.said() catch "?"});

    // First turn, then the question, then the end of the turn that asked.
    try expectCount(2, bytes, done);
    try expectCount(1, bytes, needs_you);
    try expectCount(3, bytes, "\x1b]777;");
    const asked = std.mem.indexOf(u8, bytes, needs_you).?;
    try std.testing.expect(std.mem.indexOf(u8, bytes, done).? < asked);
    try std.testing.expect(std.mem.lastIndexOf(u8, bytes, done).? > asked);
    if (comptime !is_win) {
        // The mode is on for the length of the run. A ConPTY keeps it to itself.
        try expectCount(1, bytes, "\x1b[?1004h");
        try expectCount(1, bytes, "\x1b[?1004l");
    }
    // The command got the same words, and nothing that was said.
    const told = try std.mem.replaceOwned(u8, arena, try fx.said(), "\r", "");
    try std.testing.expectEqualStrings("-t Desk done\n-t Desk needs you\n-t Desk done\n", told);
}

test "TURN-NOTIFY-PTY a short turn, a turn that was stopped and the setting off say nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(arena);
    defer fx.deinit();
    const answer = try kit.textTurn(arena, &.{ "One", " is", " told." });

    // Ten seconds are the default.
    const start = [_]Step{.{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } }};
    const once = try std.mem.concat(arena, Step, &.{ &start, try prompt(arena, "go", "One is told."), &quit });
    const short = try fx.run("{}", &.{answer}, &.{ "--name", "Desk" }, once);
    try expectCount(0, short, "\x1b]777;");

    const off = try fx.run("{\"notify\":\"off\",\"notifyAfterMs\":300}", &.{answer}, &.{ "--name", "Desk" }, once);
    try expectCount(0, off, "\x1b]777;");
    if (comptime !is_win) try expectCount(0, off, "\x1b[?1004");

    const long = try kit.textTurn(arena, &([_][]const u8{"On"} ++ @as([20][]const u8, @splat(" and on"))));
    const stop = try std.mem.concat(arena, Step, &.{
        &start,
        &.{ .{ .inject = "go" }, .{ .sleep = 200 }, .{ .inject = enter }, .{ .wait_for = .{ .text = "On and on and on and on", .timeout_ms = 30000 } } },
        &.{ .{ .inject = "\x1b" }, .{ .sleep = 1500 } },
        &quit,
    });
    const stopped = try fx.run("{\"notifyAfterMs\":300}", &.{long}, &.{ "--name", "Desk" }, stop);
    try expectCount(0, stopped, "\x1b]777;");
}

test "TURN-NOTIFY-PTY a goal is told once: when it is reached, or when it needs the person" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(arena);
    defer fx.deinit();
    const turns = [_][]const u8{
        // No verdict, with a tool call: the goal goes on by itself.
        try kit.toolCallTurn(arena, "read", "{\"path\":\"door.txt\"}", "call_1"),
        try kit.textTurn(arena, &.{ "Still", " at", " it." }),
        try kit.textTurn(arena, &.{ "I stop here.\n", "GOAL BLOCKED:", " a key" }),
    };
    const steps = try std.mem.concat(arena, Step, &.{
        &.{.{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } }},
        try prompt(arena, "/goal open the door", "The goal needs you"),
        &quit,
    });
    const bytes = try fx.run("{\"notifyAfterMs\":300}", &turns, &.{ "--name", "Desk" }, steps);
    try expectCount(1, bytes, "\x1b]777;");
    try expectCount(1, bytes, needs_you);
}

test "TURN-NOTIFY-PTY a run without the TUI says nothing, on a terminal too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(arena);
    defer fx.deinit();
    const settings = try std.fmt.allocPrint(arena, "{{\"notify\":\"bell\",\"notifyAfterMs\":0,\"notifyCommand\":[{f}]}}", .{std.json.fmt(try fx.command(0), .{})});
    const answer = try kit.textTurn(arena, &.{ "One", " is", " told." });
    // An agent is such a run as well: its parent starts it in one of these modes.
    for ([_][]const []const u8{ &.{ "-p", "go" }, &.{ "--mode", "json", "-p", "go" }, &.{ "--mode", "rpc" } }) |args| {
        const rpc = args.len == 2;
        // An rpc run ends with its input, and a Windows console has no end.
        if (rpc and is_win) continue;
        const steps: []const Step = if (rpc)
            &.{ .{ .sleep = 1000 }, .{ .inject = "{\"type\":\"prompt\",\"message\":\"go\"}" ++ enter }, .{ .wait_for = .{ .text = "agent_settled", .timeout_ms = 30000 } }, .{ .inject = "\x04" }, .{ .sleep = 900 } }
        else
            &.{ .{ .wait_for = .{ .text = " told.", .timeout_ms = 30000 } }, .{ .sleep = 900 } };
        const bytes = try fx.run(settings, &.{answer}, args, steps);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "told.") != null);
        // A ConPTY sets a title of its own, which ends with a bell.
        if (comptime !is_win) for ([_][]const u8{ "\x07", "\x1b[?1004" }) |never| try expectCount(0, bytes, never);
    }
    try std.testing.expectEqualStrings("", try fx.said());
}
