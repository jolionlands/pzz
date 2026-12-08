//! UXJ-10 (P-10): the exit screen says the session was saved.
//!
//! Pi 1.4.0 leaves the terminal with a dim `To resume this session: …` line
//! (`pi-coding-agent/dist/modes/interactive/interactive-mode.js:3476`) and
//! says nothing about the session file that is now on disk. The juice pass
//! puts a dim `Session saved · N messages` line in front of it, with the
//! session's message count, prints nothing when the run keeps no session
//! (`--no-session`), and nothing at all in `-p` / `--mode json` (those never
//! reach this code).
//!
//! The run is the real `pz` binary in a pseudo console, in a temporary home
//! with a loopback provider stub: no real credential is read or written and no
//! network is touched.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the footer of the TUI.
const ready = "%/";
/// The key that submits a line: a console wants CR.
const enter = "\r";

const cols: u16 = 120;
const rows: u16 = 40;

/// A temporary profile: a plain `settings.json` + `models.json` for a
/// Pi-profile run and the same catalog for a native one, plus the loopback
/// provider stub.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    stub: kit.Stub,

    fn init(alloc: std.mem.Allocator, turns: []const []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "profile");
        const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(cwd);
        const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
        errdefer alloc.free(profile);
        var stub = kit.Stub{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .turns = turns,
        };
        errdefer stub.deinit();
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        errdefer alloc.free(models);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
        // A native run reads the catalog from its own home.
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/models.json", .data = models });
        return .{ .tmp = tmp, .alloc = alloc, .home = home, .cwd = cwd, .profile = profile, .models = models, .stub = stub };
    }

    fn deinit(self: *Fixture) void {
        self.stub.deinit();
        self.alloc.free(self.models);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }
};

/// What a run leaves behind: the terminal's bytes from the whole run.
const Result = struct {
    raw: []u8,
    fn deinit(self: *Result, alloc: std.mem.Allocator) void {
        alloc.free(self.raw);
    }
};

/// Run `turns_wanted` stubbed turns and leave with Ctrl+C twice, then hand back
/// the bytes the run wrote.
fn runExit(alloc: std.mem.Allocator, turns_wanted: usize, pi: bool, no_session: bool) !Result {
    var owned_turns: [3][]u8 = undefined;
    const turns = try alloc.alloc([]const u8, turns_wanted);
    defer alloc.free(turns);
    for (0..turns_wanted) |i| {
        const text = try std.fmt.allocPrint(alloc, "UXJ answer {d}\n\n", .{i + 1});
        defer alloc.free(text);
        owned_turns[i] = try kit.textTurn(alloc, &.{text});
        turns[i] = owned_turns[i];
    }
    defer for (owned_turns[0..turns_wanted]) |turn| alloc.free(turn);

    var fx = try Fixture.init(alloc, turns);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    var args_buf: [10][]const u8 = undefined;
    var n: usize = 0;
    if (pi) {
        args_buf[n] = "--pi-profile";
        n += 1;
        args_buf[n] = fx.profile;
        n += 1;
        args_buf[n] = "--tui-mode";
        n += 1;
        args_buf[n] = "regular";
        n += 1;
    }
    args_buf[n] = "--provider";
    n += 1;
    args_buf[n] = "acme";
    n += 1;
    args_buf[n] = "--model";
    n += 1;
    args_buf[n] = "m";
    n += 1;
    if (no_session) {
        args_buf[n] = "--no-session";
        n += 1;
    }

    // The steps borrow the lines built here, so the lines outlive the run.
    var owned_text: [16][]u8 = undefined;
    var owned_n: usize = 0;
    defer for (owned_text[0..owned_n]) |text| alloc.free(text);

    var steps_buf: [16]InteractiveStep = undefined;
    var s: usize = 0;
    steps_buf[s] = .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } };
    s += 1;
    steps_buf[s] = .{ .sleep = 300 };
    s += 1;
    for (0..turns_wanted) |i| {
        owned_text[owned_n] = try std.fmt.allocPrint(alloc, "turn {d}{s}", .{ i + 1, enter });
        steps_buf[s] = .{ .inject = owned_text[owned_n] };
        owned_n += 1;
        s += 1;
        owned_text[owned_n] = try std.fmt.allocPrint(alloc, "UXJ answer {d}", .{i + 1});
        steps_buf[s] = .{ .wait_for = .{ .text = owned_text[owned_n], .timeout_ms = 30000 } };
        owned_n += 1;
        s += 1;
        steps_buf[s] = .{ .sleep = 250 };
        s += 1;
    }
    steps_buf[s] = .{ .inject = "\x03\x03" };
    s += 1;
    steps_buf[s] = .{ .sleep = 1200 };
    s += 1;

    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, args_buf[0..n], steps_buf[0..s]) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);
    return .{ .raw = try alloc.dupe(u8, out.output) };
}

/// The message count the exit screen announced, or null when it announced
/// nothing. Fails when the line is there but malformed or repeated.
/// The separators the console can hand back for the line's `·`: the UTF-8
/// middle dot the run writes, and the same two bytes decoded through a legacy
/// console code page (437), which is what a console that is not UTF-8 makes of
/// them - pz restores the console's own page before the exit text.
const separators = [_][]const u8{
    "Session saved \xc2\xb7 ",
    "Session saved \xe2\x94\xac\xe2\x95\x96 ",
};

fn savedCount(raw: []const u8) !?usize {
    const first = std.mem.indexOf(u8, raw, "Session saved") orelse return null;
    if (kit.count(raw, "Session saved") != 1) {
        std.debug.print("UXJ-10: the saved line is printed {d} times\n", .{kit.count(raw, "Session saved")});
        return error.TestUnexpectedResult;
    }
    var at: ?usize = null;
    var digits_at: usize = 0;
    for (separators) |marker| {
        if (std.mem.indexOfPos(u8, raw, first, marker)) |found| {
            at = found;
            digits_at = found + marker.len;
        }
    }
    if (at == null) {
        var hex_buf: [256]u8 = undefined;
        var hn: usize = 0;
        var i: usize = first;
        const stop = @min(raw.len, first + 60);
        while (i < stop) : (i += 1) {
            const one = std.fmt.bufPrint(hex_buf[hn..], "{x:0>2} ", .{raw[i]}) catch break;
            hn += one.len;
        }
        std.debug.print("UXJ-10: the saved line is not `Session saved · N messages`; bytes: {s}\n", .{hex_buf[0..hn]});
        return error.TestUnexpectedResult;
    }
    const end = std.mem.indexOfPos(u8, raw, digits_at, " messages") orelse {
        std.debug.print("UXJ-10: the saved line does not count messages\n", .{});
        return error.TestUnexpectedResult;
    };
    const count = std.fmt.parseInt(usize, raw[digits_at..end], 10) catch {
        std.debug.print("UXJ-10: the count is not a number: '{s}'\n", .{raw[digits_at..end]});
        return error.TestUnexpectedResult;
    };
    // Pi's resume hint still follows it.
    if (std.mem.indexOfPos(u8, raw, end, "To resume this session:") == null) {
        std.debug.print("UXJ-10: no resume hint after the saved line\n", .{});
        return error.TestUnexpectedResult;
    }
    return count;
}

test "UXJ-10 the exit says the session was saved, with its message count" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // A native fullscreen run of two turns: the line counts the session's
    // messages and sits in front of pi's resume hint.
    var two = try runExit(alloc, 2, false, false);
    defer two.deinit(alloc);
    const two_count = (try savedCount(two.raw)) orelse {
        std.debug.print("UXJ-10: no `Session saved` line in a native run:\n{s}\n", .{two.raw});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(two_count > 0);

    // One turn writes two fewer messages: the user's and the answer's.
    var one = try runExit(alloc, 1, false, false);
    defer one.deinit(alloc);
    const one_count = (try savedCount(one.raw)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(two_count, one_count + 2);

    // `--no-session` keeps no file, so there is nothing to say was saved.
    var kept = try runExit(alloc, 2, false, true);
    defer kept.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, null), try savedCount(kept.raw));

    // A Pi-profile inline run says it too, in the scrollback before the hint.
    var pi = try runExit(alloc, 2, true, false);
    defer pi.deinit(alloc);
    const pi_count = (try savedCount(pi.raw)) orelse {
        std.debug.print("UXJ-10: no `Session saved` line in a Pi-profile run:\n{s}\n", .{pi.raw});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(two_count, pi_count);
}
