//! A comment of the `/readfiles` viewer, from the keyboard of a real terminal
//! to the request the model gets.
//!
//! The real `pz` binary runs over a Pi profile that loads
//! `pi-files-widget-overlay` and the loopback chat-completions stub of
//! `pty_win_kit.zig`. ConPTY on Windows, forkpty on POSIX.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;

/// The startup needle (`pty_footer_cycle_test.zig`).
const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const ctrl_c = "\x03";
const cols: u16 = 100;
const rows: u16 = 30;

test "VIEWER-COMMENT-PTY c in the file viewer drafts a message and Enter sends it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const package = "profile/npm/node_modules/pi-files-widget-overlay";
    for ([_][]const u8{ "home/.pz", "work", package ++ "/src" }) |path| try iog.makePath(tmp.dir, path);
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    const profile = try iog.realpathAlloc(a, tmp.dir, "profile");
    const work = try iog.realpathAlloc(a, tmp.dir, "work");

    var stub = kit.Stub{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .turns = &.{try kit.textTurn(a, &.{"Seen it."})},
    };
    defer stub.deinit();
    for ([_][2][]const u8{
        .{ "work/notes.txt", "one\ntwo\nthree\n" },
        .{ "profile/settings.json", "{\"packages\":[\"npm:pi-files-widget-overlay\"]}" },
        .{ package ++ "/package.json", "{\"name\":\"pi-files-widget-overlay\",\"version\":\"0.6.2\",\"pi\":{\"extensions\":[\"src/index.ts\"]}}" },
        .{ package ++ "/src/index.ts", "// the extension pz runs natively" },
        .{ "profile/models.json", try std.fmt.allocPrint(a, "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}", .{stub.port()}) },
    }) |file| try tmp.dir.writeFile(iog.get(), .{ .sub_path = file[0], .data = file[1] });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const steps = [_]H.InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "/readfiles" },
        .{ .sleep = 300 },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "notes.txt", .timeout_ms = 15000 } },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "c: comment", .timeout_ms = 15000 } },
        .{ .inject = "jc" },
        .{ .wait_for = .{ .text = "Comment on line 2:", .timeout_ms = 15000 } },
        .{ .inject = "why two?" },
        .{ .sleep = 200 },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "Comment added to your message", .timeout_ms = 15000 } },
        .{ .inject = "q" },
        .{ .sleep = 200 },
        .{ .inject = "q" },
        .{ .sleep = 900 },
        .{ .snapshot = "draft" },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "Seen it.", .timeout_ms = 30000 } },
        .{ .snapshot = "sent" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&stub});
    var out = H.runPtyInteractive(alloc, work, &env, &.{ "--pi-profile", profile, "--offline", "--provider", "acme", "--model", "m", "--no-session" }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const draft = out.snapshots[0].grid;
    errdefer std.debug.print("VIEWER-COMMENT-PTY draft:\n{s}\n", .{draft});
    // The draft is the composer's text: nothing was sent, so there is no answer.
    try std.testing.expect(std.mem.indexOf(u8, draft, "Seen it.") == null);
    const at = kit.rowIndexOf(draft, "notes.txt:2") orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "notes.txt:2", "> two", "", "why two?" }, 0..) |want, row| {
        try std.testing.expectEqualStrings(want, std.mem.trim(u8, kit.rowAt(draft, at + row).?, " "));
    }
    // Enter sent it, once.
    try std.testing.expectEqual(@as(u32, 1), stub.accepted.load(.acquire));
}
